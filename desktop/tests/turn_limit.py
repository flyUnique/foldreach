"""Limit the isolated Linux or loopback macOS fixture's private UDP TURN server."""
import asyncio
import ipaddress
import json
import os
import random
import signal
import socket

JITTER_MS = (0, 10, 23, 7, 0, 2, 35, 6, 1, 21, 6, 0, 7, 14, 5, 1)


class Queue:
    """One shared sender-side FIFO, including IPv4/UDP headers. Never store the packet body."""

    def __init__(self, kbps, following=None, *, change_after=48):
        if not 1000 <= kbps <= 50000 or (following is not None and not 1000 <= following <= 50000):
            raise ValueError("Expected 1000 to 50000 kbit/s")
        self.initial = kbps
        self.bps = kbps * 1000
        self.following = following
        self.change_at = None
        self.change_after = change_after
        self.end = self.peak = 0
        self.dropped = 0

    def schedule(self, now, size):
        if self.following is not None:
            # Anchor both the 24 s Mac scene and the longer Linux session to
            # the first client datagram, independent of container startup time.
            if self.change_at is None:
                self.change_at = now + self.change_after
            elif now >= self.change_at:
                self.bps = self.following * 1000
                self.following = None
        end = max(now, self.end) + (size + 28) * 8 / self.bps
        delay = end - now
        if delay > .110:
            self.dropped += 1
            return None
        self.end = end
        self.peak = max(self.peak, delay)
        return delay


class Path:
    def __init__(self, kbps, following=None, jitter=False, loopback_port=None, *, seed=123, delay_ms=13, change_after=None):
        self.clock = asyncio.get_running_loop()
        self.start = self.clock.time()
        self.closed = asyncio.Event()
        self.local = loopback_port is not None
        if change_after is not None and (self.local or following is None or
                                         type(change_after) is not int or not 1 <= change_after <= 120):
            raise ValueError("Expected a Linux rate change after 1 to 120 seconds")
        self.queue = Queue(kbps, following, change_after=10 if self.local else (change_after or 48))
        self.jitter = jitter
        if type(delay_ms) is not int or not 0 <= delay_ms <= 200:
            raise ValueError("Invalid synthetic path delay")
        self.delay_ms = delay_ms
        if self.local and (not 1024 <= loopback_port <= 65535 or loopback_port == 3478):
            raise ValueError("Invalid test relay port")
        self.server = ("127.0.0.1", loopback_port) if self.local else ("sink.example.org", 3478)
        self.bind_address = ("127.0.0.1" if self.local else "0.0.0.0", 3478)
        if type(seed) is not int or not 1 <= seed <= 999999:
            raise ValueError("Invalid synthetic loss seed")
        self.seed = seed
        self.random = random.Random(seed)
        self.packets = self.lost = 0
        self.peers = {}
        self.client = None
        self.host = None

    def allows(self, source):
        if not self.local:
            # The two application processes share one Linux network namespace.
            if self.host is None:
                self.host = socket.gethostbyname("bench.example.org")
            return source == self.host
        # A loopback destination can still have a local interface source on macOS.
        ip = ipaddress.IPv4Address(source)
        if ip.is_unspecified or ip.is_multicast or ip.is_reserved:
            return False
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as check:
            try:
                check.bind((source, 0))
                return True
            except OSError:
                return False

    async def connect(self, address, data):
        upstream, _ = await self.clock.create_datagram_endpoint(
            lambda: Endpoint(self, address), remote_addr=self.server, family=socket.AF_INET)
        if self.client.is_closing():
            upstream.close()
            return
        self.peers[address] = upstream
        self.forward(upstream, data, None)

    def forward(self, transport, data, destination):
        self.packets += 1
        now = self.clock.time() - self.start
        if self.jitter and now > 5 and self.random.random() < .002:
            self.lost += 1
            return
        delay = self.delay_ms / 1000
        if destination is None:
            queued = self.queue.schedule(now, len(data))
            if queued is None:
                return
            delay += queued
            if self.jitter:
                delay += JITTER_MS[int(now * 13) % len(JITTER_MS)] / 1000
        self.clock.call_later(delay, self.send, transport, data, destination)

    @staticmethod
    def send(transport, data, destination):
        if not transport.is_closing():
            transport.sendto(data, destination)

    async def open(self):
        self.client, _ = await self.clock.create_datagram_endpoint(
            lambda: Endpoint(self), local_addr=self.bind_address)

    async def close(self):
        self.client.close()
        for upstream in self.peers.values():
            if upstream:
                upstream.close()
        # close() schedules the transport release. Do not reopen its UDP port
        # for a second scene until the first protocol has been detached.
        await self.closed.wait()

    def report(self, *, require_complete=True):
        if require_complete and (not self.packets or not self.peers):
            raise SystemExit("No synthetic TURN traffic")
        if require_complete and self.queue.following is not None:
            raise SystemExit("No traffic after bandwidth change")
        summary = dict(kbps=self.queue.initial, final_kbps=self.queue.bps // 1000,
                       packets=self.packets, jitter=self.jitter, delay_ms=self.delay_ms,
                       overflow=self.queue.dropped, lost=self.lost, seed=self.seed,
                       peak_ms=round(self.queue.peak * 1000, 2))
        if self.queue.change_at is not None:
            summary["change_after_s"] = self.queue.change_after
        print("LIMIT", json.dumps(summary), flush=True)


class Endpoint(asyncio.DatagramProtocol):
    def __init__(self, path, client=None):
        self.path = path
        self.client = client

    def connection_lost(self, exc):
        if self.client is None:
            self.path.closed.set()

    def datagram_received(self, data, address):
        path = self.path
        if self.client is not None:
            path.forward(path.client, data, self.client)
            return
        if address not in path.peers:
            if len(path.peers) >= 40 or not path.allows(address[0]):
                return
            path.peers[address] = None
            path.clock.create_task(path.connect(address, data))
        elif path.peers[address]:
            path.forward(path.peers[address], data, None)


async def run():
    if not os.path.exists("/.dockerenv") or os.geteuid() == 0:
        raise SystemExit("Run inside the isolated desktop fixture")
    done = asyncio.Event()
    following = os.environ.get("QA_THEN")
    change_after = os.environ.get("QA_CHANGE_AFTER")
    path = Path(int(os.environ["QA_KBPS"]), int(following) if following else None,
                os.environ["QA_JITTER"] == "1", seed=int(os.environ.get("QA_SEED", "123")),
                delay_ms=int(os.environ.get("QA_DELAY_MS", "13")),
                change_after=int(change_after) if change_after else None)
    path.clock.add_signal_handler(signal.SIGTERM, done.set)
    await path.open()
    try:
        await done.wait()
    finally:
        await path.close()
    path.report()


if __name__ == "__main__":
    asyncio.run(run())
