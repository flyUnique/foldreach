"""Run only inside the offline ephemeral container created by test-center.sh."""

import hmac
import http.client
import json
import os
import secrets
import socket
import ssl
import subprocess
import sys
import time

KEY = secrets.token_hex(32)
ADMIN = secrets.token_hex(32)
TURN = secrets.token_hex(32)
ROOM = secrets.token_hex(32)
HOST = secrets.token_hex(32)
VIEWER = secrets.token_hex(32)
PROOF = hmac.digest(KEY.encode(), ("foldreach/online/v2/" + ROOM).encode(), "sha256").hex()
GRANT = dict(room=ROOM, token=PROOF, hostID=HOST, viewerID=VIEWER, managed=True, platform="macos")
TLS = ssl.create_default_context(cafile="/test/cert.pem")
TLS.minimum_version = ssl.TLSVersion.TLSv1_3
PROCESSES = []


def unused():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


SIGNAL_PORT, ADMIN_PORT = unused(), unused()
assert SIGNAL_PORT != ADMIN_PORT


def start(enabled=True):
    env = {
        "HOST_TOKEN": KEY, "TURN_SECRET": TURN, "TURN_HOST": "turn.example.org",
        "CERT_FILE": "/test/cert.pem", "KEY_FILE": "/test/secret.key",
        "BIND": "127.0.0.1", "SIGNAL_PORT": str(SIGNAL_PORT),
        "ADMIN_PORT": str(ADMIN_PORT), "TURN_PROBE_INTERVAL": "0",
    }
    if enabled:
        env.update(CONTROL_CENTER="1", CONTROL_STANDBY="1", ADMIN_TOKEN=ADMIN, STATE_DIR="/state/private")
    process = subprocess.Popen([sys.executable, "-B", "-W", "error", "/src/server.py"], env=env,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    PROCESSES.append(process)
    return process


def stop(process, crash=False):
    if crash:
        process.kill()
    else:
        process.terminate()
    process.wait(4)
    assert process.returncode == (-9 if crash else 0), "coordinator did not exit cleanly"


def api(path="/api/status", values=None, auth=True):
    client = http.client.HTTPConnection("127.0.0.1", ADMIN_PORT, timeout=2)
    try:
        headers = {"Authorization": "Bearer " + ADMIN} if auth else {}
        if values:
            headers.update({"Content-Type": "application/json"})
        client.request("PATCH" if values else "GET", path, json.dumps(values) if values else None, headers)
        response = client.getresponse()
        assert response.status == 200, response.status
        return json.loads(response.read())
    finally:
        client.close()


def wait_ready(process, managed=True):
    for _ in range(60):
        assert process.poll() is None, "coordinator unexpectedly stopped"
        try:
            if managed:
                assert api("/readyz", auth=False)["ok"]
            else:
                with connect(role="presence", room=ROOM) as client:
                    assert read(client)["status"] == "unavailable"
            return
        except (ConnectionError, TimeoutError):
            time.sleep(.05)
    raise RuntimeError("listener not ready")


def connect(**value):
    raw = socket.create_connection(("127.0.0.1", SIGNAL_PORT), timeout=3)
    client = TLS.wrap_socket(raw, server_hostname="desk.example.org")
    assert client.version() == "TLSv1.3"
    data = json.dumps(value).encode()
    client.sendall(len(data).to_bytes(4, "big") + data)
    return client


def read(client):
    def exact(count):
        value = b""
        while len(value) < count:
            part = client.recv(count - len(value))
            assert part
            value += part
        return value

    return json.loads(exact(int.from_bytes(exact(4), "big")))


def exercise():
    # Same pair proof and server certificate before and after enabling the
    # control center. No local device secrets or simulated admin grants.
    prior = start(False)
    wait_ready(prior, managed=False)
    with connect(role="online", room=ROOM, token=PROOF) as host:
        assert read(host) == {"status": "waiting"}
        with connect(role="join", room=HOST, pair=ROOM) as viewer:
            assert read(viewer) == {"status": "paired"}
            assert "managed" not in read(host)
    stop(prior)
    primary = start()
    wait_ready(primary)
    standby = start()
    with connect(role="online", room=ROOM, token=PROOF) as host:
        assert read(host) == {"status": "waiting"}
        with connect(role="join", room=HOST, pair=ROOM) as viewer:
            assert read(viewer) == {"status": "paired"}
            assert "managed" not in read(host)
    assert not api()["devices"]
    with connect(role="policy", **GRANT) as client:
        assert read(client) == {"status": "unavailable"}
    with connect(role="online", **GRANT) as host:
        assert read(host) == {"status": "waiting", "managed": True}
        with connect(role="presence", room=ROOM) as client:
            assert read(client) == {"status": "online"}
        state = api()
        grant = state["grants"][0]
        assert grant["state"] == "waiting"
        path = "/api/grants/" + grant["id"]
        assert api(path, {"revision": grant["revision"], "label": "合成电脑", "cap": "view"})["ok"]
        with connect(role="join", room=HOST, pair=ROOM) as viewer:
            assert read(viewer) == {"status": "paired"}
            reply = read(host)
            assert reply["managed"] and reply["access"] == "view"
            host.sendall(b"loopback")
            assert viewer.recv(8) == b"loopback"
    with connect(role="policy", **GRANT) as client:
        assert read(client) == {"status": "policy", "managed": True, "access": "view"}
    assert standby.poll() is None
    stop(primary, crash=True)
    wait_ready(standby)
    state = api()
    assert state["grants"][0]["label"] == "合成电脑"
    assert state["grants"][0]["state"] == "offline"
    with connect(role="policy", **GRANT) as client:
        assert read(client)["access"] == "view"
    with connect(role="online", **GRANT) as host:
        assert read(host)["managed"]
        assert api(path, {"revision": state["grants"][0]["revision"], "cap": "blocked"})["ok"]
        assert host.recv(1) == b""
    with connect(role="policy", **GRANT) as client:
        assert read(client) == {"status": "unavailable"}
    next_leader = start()
    stop(standby)
    wait_ready(next_leader)
    with connect(role="online", **GRANT) as host:
        assert read(host) == {"status": "unavailable"}
    stop(next_leader)
    default = start(False)
    wait_ready(default, managed=False)
    with connect(role="online", room=ROOM, token=PROOF) as client:
        assert read(client) == {"status": "waiting"}
    with connect(role="online", **GRANT) as host:
        assert read(host) == {"status": "unavailable"}
    try:
        api()
    except ConnectionRefusedError:
        pass
    else:
        raise AssertionError("admin must be disabled by default")
    stop(default)


try:
    exercise()
finally:
    for item in PROCESSES:
        if item.poll() is None:
            item.kill()
        output, _ = item.communicate(timeout=3)
        assert not any(secret.encode() in output for secret in (ADMIN, KEY, TURN, PROOF, ROOM))
        if output:
            print("Coordinator diagnostic:", output.decode(errors="replace")[:1200], file=sys.stderr)
            raise AssertionError("unexpected coordinator output")

print("PASS TLS 1.3, opt-in upgrade, local API, view cap, failover on crash and stop, revocation, legacy mode.")
