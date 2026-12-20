"""Synthetic clients. All listeners use private, kernel-assigned loopback ports."""

import asyncio
import hmac
import json
import os
from pathlib import Path
import secrets
import sqlite3
import tempfile
import unittest

from server import Coordinator
from test_server import read


class Clients(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.key = secrets.token_hex(32)
        self.turn = secrets.token_hex(32)
        self.sockets = []
        self.room = secrets.token_hex(32)
        self.host = secrets.token_hex(32)
        self.viewer = secrets.token_hex(32)

    async def start_clients(self, **options):
        self.service = Coordinator(self.key, "turn.example.org", self.turn, **options)
        self.listener = await asyncio.start_server(self.service.connect, "127.0.0.1", 0)
        self.address = self.listener.sockets[0].getsockname()
        self.addAsyncCleanup(self.close_clients)

    async def close_clients(self):
        self.listener.close()
        for writer in self.sockets:
            writer.close()
        for writer in self.sockets:
            await writer.wait_closed()
        await self.listener.wait_closed()
        for _ in range(100):
            if not self.service.active:
                break
            await asyncio.sleep(.01)
        self.assertEqual(self.service.active, 0)
        self.assertFalse(self.service.waiting)

    def managed(self, role="online", room=None, **fields):
        room = room or self.room
        token = hmac.digest(self.key.encode(), ("foldreach/online/v2/" + room).encode(), "sha256").hex()
        value = dict(role=role, room=room, token=token, managed=True,
                     hostID=self.host, viewerID=self.viewer, platform="linux")
        return {**value, **fields}

    async def connect(self, **request):
        reader, writer = await asyncio.open_connection(*self.address)
        self.sockets.append(writer)
        data = json.dumps(request).encode()
        writer.write(len(data).to_bytes(4, "big") + data)
        await writer.drain()
        return reader, writer

    async def ask(self, **request):
        reader, _ = await self.connect(**request)
        return await read(reader)


class ProtocolTests(Clients):
    async def test_reserve_connections_for_viewers_and_checks(self):
        await self.start_clients(max_connections=4, max_waiting=1)
        first, _ = await self.connect(role="host", room=self.room, token=self.key)
        self.assertEqual((await read(first))["status"], "waiting")
        self.assertEqual(await self.ask(role="host", room=self.host, token=self.key), {"status": "unavailable"})
        self.assertEqual(await self.ask(role="join", room=self.room), {"status": "paired"})
        self.assertEqual((await read(first))["status"], "paired")

    async def test_managed_mode_never_silently_falls_back(self):
        await self.start_clients()
        self.assertEqual(await self.ask(**self.managed()), {"status": "unavailable"})
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})

    async def test_bounded_admission_does_not_consume_existing_slot(self):
        await self.start_clients(per_minute=2)
        self.assertEqual(await self.ask(role="host", room=self.room, token=self.key), {"status": "waiting"})
        self.assertEqual(await self.ask(role="presence", room=self.room), {"status": "unavailable"})
        self.assertEqual(await self.ask(role="join", room=self.room), {"status": "unavailable"})
        self.assertEqual(self.service.limited, 1)
        self.assertIn(("host", self.room), self.service.waiting)

    async def test_turn_rotation_excludes_unhealthy_nodes_without_changing_wire_format(self):
        await self.start_clients(turn_hosts=["east.example.org", "west.example.org"], relay_only=True)
        servers = []
        for i in range(4):
            if i == 2:
                self.service.pool.health.update({"east.example.org": False, "west.example.org": True})
            room = secrets.token_hex(32)
            host, sender = await self.connect(role="host", token=self.key, room=room)
            self.assertEqual(await read(host), {"status": "waiting"})
            self.assertEqual(await self.ask(role="join", room=room), {"status": "paired"})
            reply = await read(host)
            self.assertTrue(reply["relayOnly"])
            servers.append(reply["server"])
            sender.close()
        self.assertEqual(servers, ["east.example.org", "west.example.org", "west.example.org", "west.example.org"])


class ManagedClients(Clients):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        from center import Center
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name) / "private"
        self.center = await Center.open(self.state, audit_limit=8)
        self.addAsyncCleanup(self.center.close)
        await self.start_clients(center=self.center)

    async def register(self, **fields):
        host, writer = await self.connect(**self.managed(**fields))
        self.assertEqual(await read(host), {"status": "waiting", "managed": True})
        return host, writer

    async def change(self, scope, entry, **values):
        await self.center.edit(scope, entry["id"], {"revision": entry["revision"], **values})


class ManagedTests(ManagedClients):
    async def test_replaced_catalog_fails_closed_without_overwriting_either_file(self):
        host, _ = await self.register()
        current = self.state / "center.sqlite3"
        previous = self.state / "retained.sqlite3"
        current.rename(previous)
        current.write_bytes(b"unrecognized")
        current.chmod(0o600)
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})
        self.assertFalse(await self.center.ready())
        self.assertEqual(await asyncio.wait_for(host.read(), 1), b"")
        self.assertEqual(current.read_bytes(), b"unrecognized")
        self.assertTrue(previous.stat().st_size > 0)
        self.assertEqual(await self.ask(role="host", room=self.host, token=self.key), {"status": "waiting"})

    async def test_wrong_target_cannot_consume_a_managed_registration(self):
        host, _ = await self.register()
        self.assertEqual(await self.ask(role="join", pair=self.room, room=self.viewer), {"status": "unavailable"})
        self.assertEqual(await self.ask(role="join", pair=self.room, room=self.host), {"status": "paired"})
        self.assertEqual((await read(host))["status"], "paired")

    async def test_policy_requires_enrollment_proof_and_binding(self):
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})
        for fields in (dict(hostID="A" * 64), dict(viewerID=self.host), dict(platform="ios"),
                       dict(token=self.key), dict(managed="false"), dict(managed=False), dict(hostID=[])):
            self.assertEqual(await self.ask(**self.managed(**fields)), {"status": "unavailable"})
        self.assertEqual((await self.center.snapshot())["devices"], [])
        await self.register()
        for fields in (dict(viewerID=secrets.token_hex(32)), dict(token=self.key),
                       dict(platform="windows"), dict(managed=False), dict(room=secrets.token_hex(32))):
            self.assertEqual(await self.ask(**self.managed("policy", **fields)), {"status": "unavailable"})
        self.assertEqual(await self.ask(**self.managed("policy")),
                         {"status": "policy", "managed": True, "access": "control"})

    async def test_most_restrictive_cap_at_pair_and_after_signal_closes(self):
        host, sender = await self.register()
        snapshot = await self.center.snapshot()
        devices = {item["id"]: item for item in snapshot["devices"]}
        grant = snapshot["grants"][0]
        self.assertEqual(grant["state"], "waiting")
        self.assertEqual(grant["hostID"], self.host)
        self.assertEqual(grant["viewerID"], self.viewer)
        await self.change("devices", devices[self.host], cap="view", group="共享", label="甲")
        self.assertEqual(await self.ask(role="presence", room=self.room), {"status": "online"})
        viewer, receiver = await self.connect(role="join", room=self.host, pair=self.room)
        self.assertEqual(await read(viewer), {"status": "paired"})
        response = await read(host)
        self.assertEqual(response["status"], "paired")
        self.assertTrue(response["managed"])
        self.assertEqual(response["access"], "view")
        sender.write(b"synthetic")
        self.assertEqual(await viewer.readexactly(9), b"synthetic")
        receiver.close()
        self.assertEqual(await asyncio.wait_for(host.read(), 1), b"")
        self.assertEqual(await self.ask(**self.managed("policy")),
                         {"status": "policy", "managed": True, "access": "view"})
        await self.change("grants", grant, cap="blocked")
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})
        self.assertEqual(await self.ask(**self.managed()), {"status": "unavailable"})
        self.assertEqual((await self.center.snapshot())["grants"][0]["effective"], "blocked")

    async def test_block_cancels_waiting_and_any_forwarding_for_the_device(self):
        first, _ = await self.register()
        room = secrets.token_hex(32)
        second, _ = await self.register(room=room, viewerID=secrets.token_hex(32))
        self.assertEqual(await self.ask(role="join", room=self.host, pair=room), {"status": "paired"})
        self.assertEqual((await read(second))["access"], "control")
        snapshot = await self.center.snapshot()
        device = next(row for row in snapshot["devices"] if row["id"] == self.host)
        await self.change("devices", device, cap="blocked")
        self.assertEqual(await asyncio.wait_for(first.read(), 1), b"")
        self.assertEqual(await asyncio.wait_for(second.read(), 1), b"")
        self.assertEqual(await self.ask(role="presence", room=self.room), {"status": "unavailable"})

    async def test_unmanaged_grants_and_invitations_never_create_inventory(self):
        request = self.managed()
        await self.ask(role="online", room=self.room, token=request["token"])
        await self.ask(role="host", room=self.host, token=self.key)
        self.assertEqual((await self.center.snapshot())["grants"], [])
        self.assertEqual(await self.ask(**self.managed("policy")), {"status": "unavailable"})

    async def test_persistence_permissions_redaction_and_audit_bound(self):
        from center import Center
        await self.register()
        snapshot = await self.center.snapshot()
        entry = snapshot["grants"][0]
        for i in range(12):
            await self.change("grants", entry, label="办公" + str(i), group="东区", cap="view")
            entry = (await self.center.snapshot())["grants"][0]
        await self.close_clients()
        await self.center.close()
        reopened = await Center.open(self.state, audit_limit=8)
        self.addAsyncCleanup(reopened.close)
        snapshot = await reopened.snapshot()
        restored = snapshot["grants"][0]
        self.assertEqual(restored["state"], "offline")
        self.assertEqual(restored["label"], "办公11")
        self.assertEqual(restored["group"], "东区")
        self.assertEqual(restored["effective"], "view")
        self.assertEqual(len(snapshot["events"]), 8)
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        for file in self.state.iterdir():
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)
            for secret in (self.key, self.turn, self.room, self.managed()["token"]):
                self.assertNotIn(secret, json.dumps(snapshot))
                self.assertNotIn(secret.encode(), file.read_bytes())


class StorageTests(unittest.IsolatedAsyncioTestCase):
    async def test_unknown_files_and_versions_survive_failed_startup(self):
        from center import Center
        with tempfile.TemporaryDirectory() as path:
            file = Path(path) / "center.sqlite3"
            for data in (b"", b"damaged"):
                file.write_bytes(data)
                file.chmod(0o600)
                with self.assertRaises(Exception):
                    await Center.open(Path(path))
                self.assertEqual(file.read_bytes(), data)
            file.unlink()
            db = sqlite3.connect(str(file))
            db.execute("PRAGMA user_version=100")
            db.close()
            file.chmod(0o600)
            data = file.read_bytes()
            with self.assertRaises(ValueError):
                await Center.open(Path(path))
            self.assertEqual(file.read_bytes(), data)

    async def test_exclusive_service_ownership_and_safe_state_directory(self):
        from center import Center
        with tempfile.TemporaryDirectory() as path:
            state = Path(path) / "state"
            state.mkdir(mode=0o755)
            state.chmod(0o755)
            with self.assertRaises(ValueError):
                await Center.open(state)
            state.chmod(0o700)
            leader = await Center.open(state)
            self.addAsyncCleanup(leader.close)
            with self.assertRaises(BlockingIOError):
                await Center.open(state)
            await leader.close()
            next_leader = await Center.open(state)
            await next_leader.close()


class ProbeTests(unittest.IsolatedAsyncioTestCase):
    def test_reused_service_secrets_rejected(self):
        token = secrets.token_hex(32)
        with self.assertRaises(ValueError):
            Coordinator(token, "turn.example.org", token)
    async def test_stun_probes_match_transaction_and_success(self):
        from server import probe_turn

        async def serve(reader, writer):
            data = await reader.readexactly(20)
            self.assertEqual(data[:8], b"\0\1\0\0\x21\x12\xa4\x42")
            reply = b"\1\1\0\0" + data[4:]
            writer.write(reply if healthy else reply[:8] + bytes(12))
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        listener = await asyncio.start_server(serve, "127.0.0.1", 0)
        async with listener:
            for healthy in (True, False):
                self.assertEqual(await probe_turn(*listener.sockets[0].getsockname()), healthy)

    async def test_invalid_turn_hosts_rejected_before_dial(self):
        for host in ("127.0.0.1", "127.0.0.1:3478", "turn.example.com;unsafe", "turn.example.com\n"):
            with self.assertRaises(ValueError):
                Coordinator("z" * 32, host, "y" * 32)
