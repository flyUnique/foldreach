"""Exercise private HTTPS and TURN routing on an isolated network namespace."""

import base64
import hashlib
import hmac
import http.client
import json
from pathlib import Path
import secrets
import socket
import ssl
import struct
import sys
import time


ROOT = Path("/test")
HOME = ROOT / ("recovered" if sys.argv[1] == "recovered" else "center")
ADMIN = (HOME / "keys/admin-token").read_text().strip()
HOST = (HOME / "keys/host-token").read_text().strip()


def trusted(client):
    context = ssl.create_default_context(cafile="/test/ca.crt")
    if client:
        context.load_cert_chain("/test/client.crt", "/test/client.key")
    return context


def browser_gateway(expect_refusal=False):
    origin = "https://control.example.org:9444"
    def request(path, allowed=origin):
        web = http.client.HTTPSConnection("control.example.org", 9444, timeout=4, context=trusted(False))
        try:
            web.request("GET", path, headers={"Origin": allowed})
            response = web.getresponse()
            return response.status, response.read()
        finally:
            web.close()
    page = request("/")
    assert page[0] == 200 and b"Foldreach" in page[1] and page == request("/?client=wechat")
    assert request("/signal/lan/10.0.0.1")[0] == 403
    assert request("/signal/mesh/desk.example.org", "https://other.example.org")[0] == 403
    # An isolated, random synthetic room exercises nginx, the embedded gateway and the real TLS coordinator.
    with trusted(False).wrap_socket(socket.create_connection(("control.example.org", 9444), timeout=4),
                                    server_hostname="control.example.org") as stream:
        nonce = base64.b64encode(secrets.token_bytes(16)).decode()
        stream.sendall(("GET /signal/mesh/desk.example.org HTTP/1.1\r\nHost: control.example.org:9444\r\n"
                        "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
                        f"Sec-WebSocket-Key: {nonce}\r\nOrigin: {origin}\r\n\r\n").encode())
        with stream.makefile("rb") as reader:
            assert reader.readline(256).startswith(b"HTTP/1.1 101 ")
            while reader.readline(4096) not in (b"\r\n", b""):
                pass
            data = json.dumps({"room": secrets.token_hex(32), "role": "presence"}).encode()
            mask = secrets.token_bytes(4)
            stream.sendall(bytes([130, 128 + len(data)]) + mask + bytes(x ^ mask[i % 4] for i, x in enumerate(data)))
            if expect_refusal:
                assert reader.read(2) == b""
                print("PASS untrusted coordinator rejected after the WebSocket handshake")
                return
            opcode, length = reader.read(2)
            assert opcode == 130 and length <= 125
            assert json.loads(reader.read(length)) == {"status": "unavailable"}
    print("PASS proxy TLS, controller and WeChat pages, origin filter, WebSocket and real coordinator presence.")


def api(cert=True, auth=True, path="/api/status", edit=None):
    conn = http.client.HTTPSConnection("admin.example.org", 9443, timeout=3, context=trusted(cert))
    try:
        headers = {"Origin": "https://admin.example.org:9443"}
        if auth:
            headers["Authorization"] = "Bearer " + ADMIN
        if edit:
            headers["Content-Type"] = "application/json"
        conn.request("PATCH" if edit else "GET", path, json.dumps(edit) if edit else None, headers=headers)
        response = conn.getresponse()
        return response.status, response.read()
    finally:
        conn.close()


def connect(**request):
    client = trusted(False).wrap_socket(socket.create_connection(("desk.example.org", 46173), timeout=3),
                                         server_hostname="desk.example.org")
    data = json.dumps(request).encode()
    client.sendall(len(data).to_bytes(4, "big") + data)
    return client


def read(stream):
    size = int.from_bytes(stream.read(4), "big")
    assert 0 < size < 2048
    return json.loads(stream.read(size))


def allocate(node, account, transport):
    """Allocate and immediately release a UDP relay address using the issued account."""
    def attr(kind, value):
        return struct.pack("!HH", kind, len(value)) + value + bytes(-len(value) % 4)

    def exchange(kind, payload, key=None):
        transaction = b"\x21\x12\xa4\x42" + secrets.token_bytes(12)
        packet = struct.pack("!HH", kind, len(payload) + (24 if key else 0)) + transaction + payload
        if key:
            packet += attr(8, hmac.digest(key, packet, "sha1"))
        client.sendall(packet)
        response = client.recv(4096)
        assert response[4:20] == transaction
        reply, length = struct.unpack("!HH", response[:4])
        while len(response) < 20 + length:
            chunk = client.recv(4096)
            assert chunk
            response += chunk
        fields = {}
        at = 20
        while at < len(response):
            code, size = struct.unpack_from("!HH", response, at)
            fields[code] = response[at + 4:at + 4 + size]
            at += 4 + size + (-size % 4)
        return reply, fields

    with socket.socket(socket.AF_INET, transport) as client:
        client.settimeout(3)
        client.connect((node, 3478))
        udp = attr(0x19, b"\x11\0\0\0")
        reply, challenge = exchange(3, udp)
        assert reply == 0x113 and challenge[9][2:4] == b"\x04\x01"
        user = account["user"].encode()
        realm, nonce = challenge[0x14], challenge[0x15]
        auth = attr(6, user) + attr(0x14, realm) + attr(0x15, nonce)
        key = hashlib.md5(b":".join((user, realm, account["password"].encode()))).digest()
        reply, result = exchange(3, udp + auth, key)
        assert reply == 0x103 and 0x16 in result
        reply, result = exchange(4, attr(0x0d, bytes(4)) + auth, key)
        assert reply == 0x104 and result[0x0d] == bytes(4)


def pair():
    room = secrets.token_hex(32)
    with connect(role="host", room=room, token=HOST) as host:
        assert read(host) == {"status": "waiting"}
        with connect(role="join", room=room) as viewer:
            assert read(viewer) == {"status": "paired"}
            result = read(host)
            allocate(result["server"], result["host"], socket.SOCK_DGRAM)
            allocate(result["server"], result["viewer"], socket.SOCK_STREAM)
            return result["server"]


def managed():
    room = hashlib.sha256(b"synthetic-operation").hexdigest()
    token = hmac.digest(HOST.encode(), ("foldreach/online/v2/" + room).encode(), "sha256").hex()
    grant = dict(room=room, token=token, managed=True, hostID="a"*64, viewerID="b"*64, platform="linux")
    with connect(role="online", **grant) as host:
        response = read(host)
        if sys.argv[1] == "recovered":
            assert response == {"status": "unavailable"}
            with connect(role="policy", **grant) as client:
                assert read(client) == {"status": "unavailable"}
        else:
            assert response == {"status": "waiting", "managed": True}
        record = json.loads(api()[1])["grants"][0]
        if sys.argv[1] == "recovered":
            assert record["label"] == "合成测试机" and record["effective"] == "blocked"
        if record["cap"] != "view":
            code, _ = api(path="/api/grants/" + record["id"],
                          edit=dict(revision=record["revision"], label="合成测试机", cap="view"))
            assert code == 200
    with connect(role="policy", **grant) as client:
        assert read(client) == {"status": "policy", "managed": True, "access": "view"}


if sys.argv[1] == "badca":
    browser_gateway(expect_refusal=True)
    sys.exit(0)

if sys.argv[1] in ("both", "recovered"):
    assert api(cert=False, auth=False)[0] in (400, 403)
    assert api(auth=False)[0] == 401
    assert b"Foldreach" in api(auth=False, path="/")[1]
    expected = {"east.example.org", "west.example.org"}
else:
    expected = {"east.example.org"}
for _ in range(25):
    code, data = api()
    assert code == 200
    state = json.loads(data)
    available = {node["host"] for node in state["service"]["nodes"] if node["healthy"]}
    if available == expected:
        break
    time.sleep(.25)
assert available == expected, "unexpected probe status"
if sys.argv[-1] == "gateway":
    browser_gateway()
managed()
assert {pair() for _ in range(4)} == expected, "unhealthy TURN selected"
print("PASS mTLS admin, policy, TLS 1.3 and UDP/TCP allocations across %d TURN nodes." % len(expected))
