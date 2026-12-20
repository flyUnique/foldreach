"""Exercise the real loopback HTTP service, policy rechecks and change notifications."""

import asyncio
import json
import secrets

from test_managed import ManagedClients


class AdminTests(ManagedClients):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        from admin import Admin
        self.token = secrets.token_hex(32)
        self.metrics_token = secrets.token_hex(32)
        self.admin = Admin(self.service, self.token, metrics_token=self.metrics_token)
        self.http = await self.admin.listen(0)
        self.addAsyncCleanup(self.stop_admin)
        self.endpoint = self.http.sockets[0].getsockname()
        self.host_header = "127.0.0.1:" + str(self.endpoint[1])
        self.origin = "http://" + self.host_header

    async def stop_admin(self):
        self.http.close()
        await self.admin.shutdown()
        await self.http.wait_closed()

    async def request(self, path="/api/status", *, headers=None, payload=None, auth=True, extra=""):
        method = "PATCH" if payload is not None else "GET"
        request = {"Host": self.host_header, "Origin": self.origin}
        if auth:
            request["Authorization"] = "Bearer " + self.token
        body = b""
        if payload is not None:
            body = json.dumps(payload).encode()
            request.update({"Content-Type": "application/json", "Content-Length": str(len(body))})
        request.update(headers or {})
        fields = "".join(key + ": " + value + "\r\n" for key, value in request.items())
        reader, writer = await asyncio.open_connection(*self.endpoint)
        try:
            writer.write(f"{method} {path} HTTP/1.1\r\n{fields}{extra}\r\n".encode() + body)
            await writer.drain()
            head = (await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)).decode()
            code = int(head.split()[1])
            data = await reader.read()
            return code, head, data
        finally:
            writer.close()
            await writer.wait_closed()

    async def status(self, **kwargs):
        code, head, data = await self.request(**kwargs)
        self.assertEqual(code, 200)
        self.assertIn("Cache-Control: no-store", head)
        self.assertIn("frame-ancestors 'none'", head)
        return json.loads(data)

    async def test_metrics_readiness_and_least_privilege(self):
        self.assertEqual(self.endpoint[0], "127.0.0.1")
        for endpoint in ("/healthz", "/readyz"):
            self.assertEqual((await self.request(endpoint, auth=False))[0], 200)
        self.service.pool.health["turn.example.org"] = False
        self.service.relay_only = True
        self.assertEqual((await self.request("/readyz", auth=False))[0], 503)
        self.assertEqual((await self.request("/metrics", auth=False))[0], 401)
        headers = {"Authorization": "Bearer " + self.metrics_token}
        self.assertEqual((await self.request(headers=headers))[0], 401)
        await self.register()
        code, _, metrics = await self.request("/metrics", headers=headers)
        self.assertEqual(code, 200)
        self.assertIn(b"foldreach_waiting 1\n", metrics)
        self.assertNotIn(self.host.encode(), metrics)
        self.assertNotIn(self.token.encode(), metrics)

    async def test_fail_closed_origins_authorization_and_http_framing(self):
        self.assertEqual((await self.request(auth=False))[0], 401)
        self.assertEqual((await self.request(headers={"Authorization": "Bearer invalid"}))[0], 401)
        for headers in ({"Host": "evil.example.org"}, {"Origin": "null"},
                        {"Origin": "https://wrong.example.org"}, {"Sec-Fetch-Site": "cross-site"}):
            self.assertEqual((await self.request(headers=headers))[0], 403)
        for extra in ("hOst: fake\r\n", "Authorization: ignored\r\n", "Transfer-Encoding: chunked\r\n"):
            self.assertEqual((await self.request(extra=extra))[0], 400)
        for path in ("/api/status?key=ignored", "/../server.py", "//control", "/api/status%00", "/admin.py"):
            self.assertIn((await self.request(path))[0], (400, 404))
        self.admin.origin = "https://admin.example.org"
        self.assertEqual((await self.request())[0], 403)
        self.assertEqual((await self.request(headers={"Origin": self.admin.origin, "Host": "admin.example.org"}))[0], 200)

    async def test_notify_and_edit_with_optimistic_revision(self):
        state = await self.status()
        changed = asyncio.create_task(self.status(headers={"X-Wait-Version": state["version"]}))
        await asyncio.sleep(.04)
        self.assertFalse(changed.done())
        host, _ = await self.register()
        grant = (await changed)["grants"][0]
        self.assertEqual(grant["state"], "waiting")
        path = "/api/grants/" + grant["id"]
        values = {"revision": grant["revision"], "label": "办公室电脑", "group": "设计部", "cap": "view"}
        for invalid in ({"label": "a" * 65}, {"group": "a\n"}, {"cap": "admin"}, {"revision": True},
                        {"hostID": self.viewer}, {"group": []}, {"label": "\ud800"}, {"revision": None}):
            self.assertEqual((await self.request(path, payload={**values, **invalid}))[0], 400)
        self.assertEqual((await self.request(path, payload=values, auth=False))[0], 401)
        self.assertEqual((await self.request(path, payload=values, headers={"Content-Type": "text/plain"}))[0], 400)
        self.assertEqual((await self.request(path, payload=values))[0], 200)
        self.assertEqual((await self.request(path, payload={**values, "cap": "control"}))[0], 409)
        updated = (await self.status())["grants"][0]
        self.assertEqual(updated["effective"], "view")
        self.assertEqual(updated["group"], "设计部")
        self.assertEqual((await self.ask(**self.managed("policy")))["access"], "view")
        state = await self.status()
        device = next(row for row in state["devices"] if row["id"] == self.viewer)
        code, _, _ = await self.request("/api/devices/" + self.viewer,
                                        payload={"revision": device["revision"], "cap": "blocked"})
        self.assertEqual(code, 200)
        self.assertEqual(await asyncio.wait_for(host.read(), 1), b"")
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})

    def test_admin_and_monitor_tokens_must_be_distinct_and_valid(self):
        from admin import Admin
        for token in ("", "z" * 64, self.key, self.turn, self.metrics_token):
            with self.assertRaises(ValueError):
                Admin(self.service, token, metrics_token=self.metrics_token)
        for origin in ("http://public.example.org", "https://public.example.org/",
                       "https://a:b@public.example.org", "https://admin.example.org?a", "https://bad\n"):
            with self.assertRaises(ValueError):
                Admin(self.service, self.token, origin=origin)
