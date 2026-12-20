"""Loopback-only, bounded HTTP/1.1 surface for the optional Foldreach catalog."""

import asyncio
import hashlib
import hmac
from http import HTTPStatus
import json
import os
from pathlib import Path
import re
import socket
import time

from center import Conflict
from server import object_fields, RateGate


_ASSETS = {
    "/": ("index.html", "text/html"),
    "/app.js": ("app.js", "text/javascript"),
    "/app.css": ("app.css", "text/css"),
    "/mark.svg": ("mark.svg", "image/svg+xml"),
}
_POLICY = ("default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; "
           "frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
_HEADERS = ("Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
            "Cross-Origin-Resource-Policy: same-origin\r\n"
            "X-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n"
            "Permissions-Policy: camera=(), microphone=(), geolocation=(), display-capture=()\r\n"
            f"Content-Security-Policy: {_POLICY}\r\nConnection: close\r\n")


def _json(code, value):
    return code, "application/json", json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


def _status(code):
    return _json(code, {"ok": code == 200})


def instance_id():
    """Containers sharing a network namespace may also share their host name."""
    try:
        namespace = os.readlink("/proc/self/ns/pid")
    except OSError:
        namespace = ""
    return hashlib.sha256((socket.gethostname() + namespace).encode()).hexdigest()[:16]


async def _request(reader):
    head = (await reader.readuntil(b"\r\n\r\n")).decode("ascii")
    first, *lines = head[:-4].split("\r\n")
    method, path, protocol = first.split(" ")
    if protocol != "HTTP/1.1" or not re.fullmatch(r"/[a-zA-Z0-9./_-]{0,140}", path):
        raise ValueError()
    fields = {}
    for line in lines:
        name, separator, value = line.partition(":")
        name = name.lower()
        if (not separator or not re.fullmatch("[a-z0-9-]+", name)
                or not value.isprintable() or name in fields or name in ("transfer-encoding", "expect")):
            raise ValueError()
        fields[name] = value.strip()
    size = fields.get("content-length", "0")
    if not re.fullmatch("[0-9]{1,4}", size) or int(size) > 2048:
        raise ValueError()
    if method != "PATCH" and size != "0":
        raise ValueError()
    return method, path, fields, await reader.readexactly(int(size))


class Admin:
    """Only the two health checks and the static sign-in page are public."""

    def __init__(self, service, token, origin="", metrics_token=""):
        secrets = [token] + ([metrics_token] if metrics_token else [])
        if (len(set(secrets)) != len(secrets)
                or any(not re.fullmatch("[0-9a-f]{64}", item)
                       or item == service.token or item.encode() == service.turn_secret for item in secrets)):
            raise ValueError("Use independent 32-byte hexadecimal admin and metrics secrets")
        if origin and not re.fullmatch(r"https://[a-z0-9][a-z0-9.-]*(?::[0-9]{1,5})?", origin):
            raise ValueError("Expected an exact HTTPS origin")
        self.origin = origin
        self.service = service
        self.center = service.center
        self._token = "Bearer " + token
        self._metrics = ("Bearer " + metrics_token) if metrics_token else None
        self._rate = RateGate(600)
        self._clients = set()
        self._watchers = 0
        self._failures = 0
        self._instance = instance_id()

    async def listen(self, port):
        return await asyncio.start_server(self._handle, "127.0.0.1", port, limit=8192, backlog=32)

    async def shutdown(self):
        clients = list(self._clients)
        for task in clients:
            task.cancel()
        await asyncio.gather(*clients, return_exceptions=True)

    async def _handle(self, reader, writer):
        task = asyncio.current_task()
        self._clients.add(task)
        try:
            try:
                if len(self._clients) > 32:
                    response = _status(503)
                else:
                    request = await asyncio.wait_for(_request(reader), 4)
                    response = await self._route(*request, writer.get_extra_info("sockname")[1])
            except (ValueError, asyncio.LimitOverrunError, RecursionError):
                response = _status(400)
            except Conflict:
                response = _status(409)
            except KeyError:
                response = _status(404)
            except OSError:
                response = _status(503)
            code, mime, data = response
            head = (f"HTTP/1.1 {code} {HTTPStatus(code).phrase}\r\n{_HEADERS}"
                    f"Content-Type: {mime}; charset=utf-8\r\nContent-Length: {len(data)}\r\n\r\n")
            writer.write(head.encode() + data)
            await asyncio.wait_for(writer.drain(), 5)
        except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError):
            pass
        finally:
            self._clients.discard(task)
            writer.close()
            try:
                await asyncio.wait_for(writer.wait_closed(), 2)
            except (OSError, asyncio.TimeoutError):
                pass

    async def _route(self, method, path, headers, body, port):
        origin = self.origin or f"http://127.0.0.1:{port}"
        if (headers.get("host") != origin.split("://", 1)[1] or headers.get("origin", origin) != origin
                or headers.get("sec-fetch-site", "none") not in ("same-origin", "none")):
            return _status(403)
        if method == "GET" and path in _ASSETS:
            name, mime = _ASSETS[path]
            return 200, mime, (Path(__file__).with_name("panel") / name).read_bytes()
        if method == "GET" and path == "/healthz":
            return _status(200)
        if method == "GET" and path == "/readyz":
            reachable = any(value is not False for value in self.service.pool.health.values())
            ready = await self.center.ready() and (reachable or not self.service.relay_only)
            return _status(200 if ready else 503)
        if not self._rate.allow("admin"):
            return _status(429)
        credential = headers.get("authorization", "")
        monitoring = path == "/metrics" and self._metrics and hmac.compare_digest(credential, self._metrics)
        if not hmac.compare_digest(credential, self._token) and not monitoring:
            self._failures += 1
            return _status(401)
        if method == "GET" and path == "/metrics":
            return 200, "text/plain", self._metrics_text()
        if method == "GET" and path == "/api/status":
            version = headers.get("x-wait-version")
            if version:
                if self._watchers >= 16:
                    return _status(429)
                self._watchers += 1
                try:
                    await self.center.wait(version)
                finally:
                    self._watchers -= 1
            version = self.center.version
            data = await self.center.snapshot()
            data.update(version=version, service=self._status(), now=int(time.time()))
            return _json(200, data)
        edit = re.fullmatch(r"/api/(devices|grants)/([0-9a-f]{64})", path)
        if method == "PATCH" and edit:
            if headers.get("content-type", "").split(";")[0].lower() != "application/json":
                return _status(400)
            changes = json.loads(body.decode("utf-8"), object_pairs_hook=object_fields)
            await self.center.edit(*edit.groups(), changes)
            return _status(200)
        return _status(404)

    def _counts(self):
        service = self.service
        return {
            "connections": service.active,
            "waiting": len(service.waiting),
            "matches_total": service.matched,
            "unavailable_total": service.rejected,
            "limited_total": service.limited,
            "managed_denied_total": self.center.denied,
            "policy_checks_total": self.center.checks,
            "admin_auth_failures_total": self._failures,
        }

    def _status(self):
        service = self.service
        return {
            **self._counts(),
            "instance": self._instance,
            "uptime": int(time.monotonic() - service.started),
            "maxConnections": service.max_connections,
            "maxWaiting": service.max_waiting,
            "perMinute": service.rate.limit,
            "relayOnly": service.relay_only,
            "storageOK": not self.center.failed,
            "nodes": [
                {"host": host, "healthy": status, "selections": service.pool.allocations[host]}
                for host, status in service.pool.health.items()
            ],
        }

    def _metrics_text(self):
        lines = [f"foldreach_{name} {value}" for name, value in self._counts().items()]
        for host, status in self.service.pool.health.items():
            value = -1 if status is None else int(status)
            lines.append(f'foldreach_turn_reachable{{node="{host}"}} {value}')
            lines.append(f'foldreach_turn_selections_total{{node="{host}"}} {self.service.pool.allocations[host]}')
        return ("\n".join(lines) + "\n").encode()
