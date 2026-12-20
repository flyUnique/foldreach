"""An ephemeral UDP TURN endpoint for test-mac-resources.py. Bind both ports to loopback."""
import asyncio
import contextlib
import os
import secrets
import socket
import struct
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "desktop/tests"))
from turn_limit import Path as Route

IMAGE = "coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93"


def wait_for_relay(port):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
        client.settimeout(1)
        client.connect(("127.0.0.1", port))
        for _ in range(5):
            transaction = secrets.token_bytes(12)
            client.send(struct.pack("!HHI", 1, 0, 0x2112A442) + transaction)
            try:
                reply = client.recv(1024)
                if reply[:2] == b"\x01\x01" and reply[8:20] == transaction:
                    return
            except (ConnectionRefusedError, socket.timeout):
                continue
        raise SystemExit("The private TURN fixture did not answer STUN")


@contextlib.contextmanager
def relay(tmp):
    """Own the credential file and the container for the duration of one test suite."""
    secret = secrets.token_hex(24)
    config = tmp / "turn.conf"
    with config.open("x") as dest:
        config.chmod(0o600)
        dest.write("no-cli\nno-tls\nno-dtls\nno-multicast-peers\nno-tcp\nlt-cred-mech\n"
                   "realm=turn.example.org\nuser=bench:" + secret + "\nno-software-attribute\n"
                   "userdb=/tmp/db\npidfile=/tmp/turn.pid\nlog-file=stdout\n")
    command = ["docker", "run", "--rm", "-d", "--user", f"{os.getuid()}:{os.getgid()}",
               "--log-driver=none", "--read-only", "--tmpfs", "/tmp", "--memory=160m", "--memory-swap=160m",
               "-p", "127.0.0.1::3478/udp", "-v", f"{config}:/turn.conf:ro", IMAGE, "-c", "/turn.conf"]
    cid = subprocess.check_output(command, text=True).strip()
    try:
        address = subprocess.check_output(["docker", "port", cid, "3478/udp"], text=True).strip()
        if address.count(":") != 1 or not address.startswith("127.0.0.1:"):
            raise SystemExit("Unexpected test relay binding")
        port = int(address.split(":")[1])
        wait_for_relay(port)
        yield port, secret
    finally:
        subprocess.run(["docker", "stop", "-t", "1", cid], check=True, stdout=subprocess.DEVNULL)
        config.unlink(missing_ok=True)


async def exercise(measure, program, kbps, jitter, scenes, following=None, *, delay_ms=13):
    # Run blocking peer management off the forwarding loop. Every scene gets
    # a fresh traffic model, separate ICE allocations and independent counters.
    with relay(program.parent) as (port, secret):
        for scene in scenes:
            route = Route(kbps, following=following, jitter=jitter, loopback_port=port, delay_ms=delay_ms)
            await route.open()
            measured = False
            try:
                await asyncio.to_thread(measure, program, "auto", scene, secret)
                measured = True
            finally:
                await route.close()
                # A missed switch is where queue counters are most useful.
                # Retain partial counters without hiding a peer failure that
                # happened before the scheduled rate change.
                if measured or route.packets:
                    route.report(require_complete=measured)
