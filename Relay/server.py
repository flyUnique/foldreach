"""Foldreach TLS rendezvous. No desktop frames or input events use this socket."""

import asyncio
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import signal
import ssl
import stat
import time
from collections import OrderedDict
from contextlib import AsyncExitStack
from pathlib import Path


def object_fields(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("Duplicate field")
    return value


async def send(writer, **fields):
    fields["protocol"] = "foldreach/1"
    data = json.dumps(fields, separators=(",", ":")).encode()
    writer.write(len(data).to_bytes(4, "big") + data)
    await writer.drain()


async def registration(reader):
    size = int.from_bytes(await reader.readexactly(4), "big")
    if not 0 < size <= 1024:
        raise ValueError()
    value = json.loads((await reader.readexactly(size)).decode("utf-8"), object_pairs_hook=object_fields)
    if not isinstance(value, dict):
        raise ValueError()
    if "protocol" in value and value["protocol"] != "foldreach/1":
        raise ValueError()
    return value


async def forward(reader, writer):
    remaining = 512 * 1024
    while remaining:
        chunk = await reader.read(min(remaining, 16384))
        if not chunk:
            return
        remaining -= len(chunk)
        writer.write(chunk)
        await writer.drain()


async def race(awaitables, timeout):
    jobs = [asyncio.ensure_future(work) for work in awaitables]
    try:
        await asyncio.wait(jobs, timeout=timeout, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for job in jobs:
            job.cancel()
        await asyncio.gather(*jobs, return_exceptions=True)


class RateGate:
    """Per-source token buckets. Keep only a bounded, in-memory address table."""

    def __init__(self, per_minute):
        if not 1 <= per_minute <= 60000:
            raise ValueError("Invalid request budget")
        self.limit = per_minute
        self.sources = OrderedDict()

    def allow(self, source):
        now = time.monotonic()
        tokens, last = self.sources.pop(source, (self.limit, now))
        tokens = min(self.limit, tokens + (now - last) * self.limit / 60)
        allowed = tokens >= 1
        self.sources[source] = (tokens - int(allowed), now)
        if len(self.sources) > 4096:
            self.sources.popitem(last=False)
        return allowed


async def probe_turn(host, port=3478):
    """One bounded TCP STUN binding transaction, without a TURN credential."""
    async def check():
        reader, writer = await asyncio.open_connection(host, port)
        try:
            transaction = b"\x21\x12\xa4\x42" + secrets.token_bytes(12)
            writer.write(b"\x00\x01\0\0" + transaction)
            await writer.drain()
            header = await reader.readexactly(20)
            size = int.from_bytes(header[2:4], "big")
            if header[:2] != b"\x01\x01" or header[4:] != transaction or size > 4096 or size % 4:
                return False
            await reader.readexactly(size)
            return True
        finally:
            writer.close()
            await writer.wait_closed()

    try:
        return await asyncio.wait_for(check(), 3)
    except (asyncio.TimeoutError, OSError, asyncio.IncompleteReadError):
        return False


class TurnPool:
    """Return one server for both peers, preserving the original client schema."""

    def __init__(self, hosts):
        if not 1 <= len(hosts) <= 16 or len(set(hosts)) != len(hosts):
            raise ValueError("Specify one to sixteen distinct TURN hosts")
        for host in hosts:
            labels = host.split(".")
            if (len(host) > 253 or len(labels) < 2 or not re.match("[a-zA-Z]", labels[-1])
                    or not all(re.fullmatch("[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
                               for label in labels)):
                raise ValueError("Invalid TURN domain")
        self.health = dict.fromkeys(hosts)
        self.allocations = dict.fromkeys(hosts, 0)
        self.index = 0

    def choose(self):
        # All probes can fail on a TCP-restricted network where UDP still works.
        nodes = [host for host, ok in self.health.items() if ok is not False] or list(self.health)
        host = nodes[self.index % len(nodes)]
        self.index += 1
        self.allocations[host] += 1
        return host

    async def monitor(self, interval):
        while True:
            results = await asyncio.gather(*(probe_turn(host) for host in self.health))
            self.health = dict(zip(self.health, results))
            await asyncio.sleep(interval)


class Coordinator:
    def __init__(self, token, turn_host, turn_secret, relay_only=False, *, center=None,
                 max_connections=256, max_waiting=None, per_minute=600, turn_hosts=None):
        if not (32 <= len(token) <= 128 and token.isascii() and len(turn_secret) >= 32 and token != turn_secret):
            raise ValueError("Use independent random secrets of at least 32 characters")
        self.token = token
        self.relay_only = relay_only
        self.max_waiting = max_connections if max_waiting is None else max_waiting
        if not 1 <= self.max_waiting <= max_connections <= 8192:
            raise ValueError("Invalid connection limit")
        self.pool = TurnPool(turn_hosts if turn_hosts is not None else [turn_host])
        self.turn_secret = turn_secret.encode()
        self.center = center
        self.rate = RateGate(per_minute)
        self.id_rate = RateGate(30)
        self.max_connections = max_connections
        self.preparing = set()
        self.clients = set()
        self.waiting = {}
        self.active = 0
        self.started = time.monotonic()
        self.matched = self.rejected = self.limited = 0
        self.heartbeat = 20
        self.reply_limit = 8

    def account(self):
        # coturn REST credentials are short-lived and unique per side.
        user = str(int(time.time()) + 3600) + ":" + secrets.token_hex(12)
        digest = hmac.digest(self.turn_secret, user.encode(), hashlib.sha1)
        return dict(user=user, password=base64.b64encode(digest).decode())

    def valid_token(self, role, room, token):
        if not isinstance(token, str) or not token.isascii():
            return False
        if role == "host":
            return hmac.compare_digest(token, self.token)
        if role in ("online", "policy"):
            context = ("foldreach/online/v2/" + room).encode()
            expected = hmac.digest(self.token.encode(), context, "sha256").hex()
            return hmac.compare_digest(token, expected)
        return False

    async def wait_for_viewer(self, reader, writer, joined, online):
        # Read only during idle time. No registration bytes may cross into the
        # peer handshake once both clients receive their "paired" replies.
        response = asyncio.create_task(registration(reader))
        try:
            while not joined.done():
                done, _ = await asyncio.wait(
                    [joined, response], timeout=self.heartbeat if online else 305,
                    return_when=asyncio.FIRST_COMPLETED)
                if response in done or (not done and not online):
                    return False
                if not done:
                    await asyncio.wait_for(send(writer, status="heartbeat"), timeout=8)
                    # Finish consuming this reply even when a viewer arrives at
                    # the same time. Never splice a pong into the peer handshake.
                    if await asyncio.wait_for(response, self.reply_limit) != {"role": "pong"}:
                        return False
                    response = asyncio.create_task(registration(reader))
            return not joined.cancelled()
        finally:
            response.cancel()
            await asyncio.gather(response, return_exceptions=True)

    def id_slot(self, device_id):
        # Only short-lived, explicitly advertised invitations. Scan the bounded
        # waiting table so cancellation and regular QR joins remove the alias too.
        for slot, (_, _, key) in self.waiting.items():
            if key is not None and slot[1].startswith(device_id):
                return slot
        return None

    async def host(self, slot, reader, writer, grant, public_key=None):
        managed = {}
        if grant is not None:
            self.preparing.add(slot)
            try:
                if not await self.center.check(grant, "online", writer):
                    await self.reject(writer)
                    return
            finally:
                self.preparing.discard(slot)
            managed["managed"] = True
        joined = asyncio.get_running_loop().create_future()
        entry = (joined, grant.host if grant else None, public_key)
        self.waiting[slot] = entry
        try:
            await send(writer, status="waiting", **managed)
            if not await self.wait_for_viewer(reader, writer, joined, slot[0] == "online"):
                return
            other_reader, other_writer, details = joined.result()
            if grant is not None:
                access = await self.center.check(grant, "paired", writer)
                if access is None or writer.is_closing():
                    await self.reject(other_writer)
                    return
                managed["access"] = access
            # Only the authenticated host gets credentials. It releases the
            # viewer account after interactive approval or a valid saved grant.
            await send(writer, status="paired", server=self.pool.choose(), relayOnly=self.relay_only,
                       host=self.account(), viewer=self.account(), **managed)
            await send(other_writer, status="paired", **details)
            self.matched += 1
            await race([forward(reader, other_writer), forward(other_reader, writer)], 180)
        finally:
            if grant is not None:
                self.center.depart(writer)
            if self.waiting.get(slot) is entry:
                del self.waiting[slot]
            if joined.done() and not joined.cancelled():
                _, other_writer, _ = joined.result()
                other_writer.close()
            else:
                joined.cancel()

    async def reject(self, writer):
        self.rejected += 1
        await send(writer, status="unavailable")

    async def connect(self, reader, writer):
        task = asyncio.current_task()
        self.clients.add(task)
        self.active += 1
        try:
            if self.active > self.max_connections:
                self.limited += 1
                return
            request = await asyncio.wait_for(registration(reader), timeout=6)
            if not self.rate.allow(writer.get_extra_info("peername")[0]):
                self.limited += 1
                await self.reject(writer)
                return
            role, room = request.get("role"), request.get("room")
            managed = request.get("managed", False)
            if (type(managed) is not bool
                    or managed and (self.center is None or role not in ("online", "policy"))
                    or not managed and (role == "policy" or {"hostID", "viewerID", "platform"} & request.keys())):
                await self.reject(writer)
                return
            public_key = None
            by_id = role == "joinID"
            if by_id:
                if not self.id_rate.allow(writer.get_extra_info("peername")[0]):
                    self.limited += 1
                    await self.reject(writer)
                    return
                if (set(request) != {"protocol", "role", "room"} or not isinstance(room, str)
                        or not re.fullmatch("[0-9A-F]{10}", room)):
                    await self.reject(writer)
                    return
                slot = self.id_slot(room.lower())
                if slot is None:
                    await self.reject(writer)
                    return
                role, room = "join", slot[1]
            if isinstance(room, str) and re.fullmatch("[0-9a-f]{64}", room):
                if role == "hostID":
                    public_key = request.get("publicKey")
                    if (set(request) != {"protocol", "role", "room", "publicKey", "token"}
                            or not isinstance(public_key, str) or not self.valid_token("host", room, request["token"])):
                        await self.reject(writer)
                        return
                    try:
                        raw = base64.b64decode(public_key, validate=True)
                    except ValueError:
                        raw = b""
                    if (len(raw) != 32 or base64.b64encode(raw).decode() != public_key
                            or hashlib.sha256(raw).hexdigest() != room or self.id_slot(room[:10]) is not None):
                        await self.reject(writer)
                        return
                    role = "host"
                if self.valid_token(role, room, request.get("token")):
                    grant = self.center.identify(request) if managed else None
                    if managed and grant is None:
                        await self.reject(writer)
                        return
                    if role == "policy":
                        access = await self.center.check(grant, role)
                        if access is None:
                            await self.reject(writer)
                        else:
                            await send(writer, status="policy", managed=True, access=access)
                        return
                    slot = (role, room)
                    if slot not in self.waiting and slot not in self.preparing:
                        if len(self.waiting) + len(self.preparing) >= self.max_waiting:
                            self.limited += 1
                            await self.reject(writer)
                            return
                        await self.host(slot, reader, writer, grant, public_key)
                        return
                if role == "presence" and ("online", room) in self.waiting:
                    await send(writer, status="online")
                    return
                if role == "join":
                    pair = request.get("pair")
                    entry = None
                    if isinstance(pair, str) and re.fullmatch("[0-9a-f]{64}", pair):
                        slot = ("online", pair)
                        entry = self.waiting.get(slot)
                        if entry and entry[1] is not None and entry[1] != room:
                            await self.reject(writer)
                            return
                        self.waiting.pop(slot, None)
                    if entry is None:
                        entry = self.waiting.pop(("host", room), None)
                    if entry and not entry[0].done():
                        joined, _, key = entry
                        joined.set_result((reader, writer, {"publicKey": key} if by_id else {}))
                        # The host coroutine owns both byte streams until it closes us.
                        await writer.wait_closed()
                        return
            await self.reject(writer)
        except (asyncio.TimeoutError, OSError, asyncio.IncompleteReadError, ValueError, RecursionError):
            pass
        finally:
            writer.close()
            try:
                await asyncio.wait_for(writer.wait_closed(), 4)
            except (OSError, asyncio.TimeoutError):
                pass
            finally:
                self.clients.discard(task)
                self.active -= 1

    async def shutdown(self):
        clients = list(self.clients)
        for task in clients:
            task.cancel()
        await asyncio.gather(*clients, return_exceptions=True)


def _flag(key):
    if os.environ.get(key, "0") not in ("0", "1"):
        raise ValueError(f"Invalid setting: {key}")
    return os.environ.get(key) == "1"


def _number(key, default, minimum=1, maximum=65535):
    value = os.environ.get(key, str(default))
    if not re.fullmatch(r"[0-9]{1,6}", value) or not minimum <= int(value) <= maximum:
        raise ValueError(f"Invalid setting: {key}")
    return int(value)


async def _open_center():
    from center import Center
    standby = _flag("CONTROL_STANDBY")
    while True:
        try:
            return await Center.open(
                os.environ["STATE_DIR"],
                audit_limit=_number("AUDIT_LIMIT", 5000, maximum=100000),
                audit_days=_number("AUDIT_DAYS", 30, maximum=365),
                default_cap=os.environ.get("DEFAULT_CAP", "control"),
                max_grants=_number("MAX_GRANTS", 2000, maximum=10000))
        except BlockingIOError:
            if not standby:
                raise
            await asyncio.sleep(.5)


async def _close(listener, handler):
    listener.close()
    await handler.shutdown()
    await listener.wait_closed()


async def _stop(jobs):
    for job in jobs:
        job.cancel()
    await asyncio.gather(*jobs, return_exceptions=True)


def read_secret(key, optional=False):
    """Use an owner-only file where configured. Never print values or file contents."""
    filename = os.environ.get(key + "_FILE")
    if not filename:
        return os.environ.get(key, "") if optional else os.environ[key]
    info = Path(filename).lstat()
    if (key in os.environ or not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 256):
        raise ValueError(f"Invalid private file for {key}")
    return Path(filename).read_text(encoding="ascii").rstrip("\n")


async def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(os.environ["CERT_FILE"], os.environ["KEY_FILE"])
    if os.name == "posix":
        asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, asyncio.current_task().cancel)
    hosts = os.environ.get("TURN_HOSTS", "")
    connections = _number("MAX_CONNECTIONS", 256, maximum=8192)
    service = Coordinator(
        read_secret("HOST_TOKEN"), os.environ.get("TURN_HOST", ""), read_secret("TURN_SECRET"),
        relay_only=_flag("RELAY_ONLY"), max_connections=connections,
        max_waiting=_number("MAX_WAITING", connections, maximum=connections),
        per_minute=_number("REQUESTS_PER_MINUTE", 600, maximum=60000),
        turn_hosts=[host.strip().lower() for host in hosts.split(",")] if hosts else None)
    interval = _number("TURN_PROBE_INTERVAL", 30 if hosts else 0, minimum=0, maximum=3600)
    async with AsyncExitStack() as stack:
        jobs = []
        if _flag("CONTROL_CENTER"):
            # Unmanaged installations, including single-file containers, need
            # neither the HTTP surface nor any writable storage.
            from admin import Admin
            service.center = await _open_center()
            stack.push_async_callback(service.center.close)
            admin = Admin(service, read_secret("ADMIN_TOKEN"), os.environ.get("ADMIN_ORIGIN", ""),
                          read_secret("METRICS_TOKEN", optional=True))
            listener = await admin.listen(_number("ADMIN_PORT", 8788))
            stack.push_async_callback(_close, listener, admin)
        elif _flag("CONTROL_STANDBY"):
            raise ValueError("Control center required for standby")
        server = await asyncio.start_server(
            service.connect, os.environ.get("BIND", "0.0.0.0"), _number("SIGNAL_PORT", 46173),
            ssl=context, ssl_handshake_timeout=6)
        stack.push_async_callback(_close, server, service)
        stack.push_async_callback(_stop, jobs)
        if interval:
            jobs.append(asyncio.create_task(service.pool.monitor(interval)))
        if service.center:
            jobs.append(asyncio.create_task(service.center.maintain()))
        # Both listeners start accepting immediately. Shutdown closes clients
        # and drains the catalog worker before releasing the leadership lock.
        if jobs:
            await asyncio.gather(*jobs)
        else:
            await asyncio.Future()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except (KeyboardInterrupt, asyncio.CancelledError):
        pass
