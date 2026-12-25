import asyncio
import base64
import hashlib
import hmac
import json
import time
import unittest

from server import Coordinator


async def read(reader):
    size = int.from_bytes(await asyncio.wait_for(reader.readexactly(4), 2), "big")
    value = json.loads(await reader.readexactly(size))
    value.pop("protocol", None)
    return value


class ServerTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.key = "a" * 32
        self.coordinator = Coordinator(self.key, "turn.example.org", "s" * 32)
        self.server = await asyncio.start_server(self.coordinator.connect, "127.0.0.1", 0)
        self.address = self.server.sockets[0].getsockname()
        self.clients = []

    async def asyncTearDown(self):
        for writer in self.clients:
            writer.close()
            await writer.wait_closed()
        self.server.close()
        await self.server.wait_closed()
        for _ in range(50):
            if self.coordinator.active == 0:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(self.coordinator.active, 0)
        self.assertFalse(self.coordinator.waiting)

    async def register(self, role, token=None, room="1" * 64, pair=None, protocol=None, **extra):
        reader, writer = await asyncio.open_connection(*self.address)
        self.clients.append(writer)
        value = dict(role=role, room=room, **extra)
        if token is not None:
            value["token"] = token
        if pair is not None:
            value["pair"] = pair
        if protocol is not None:
            value["protocol"] = protocol
        data = json.dumps(value).encode()
        writer.write(len(data).to_bytes(4, "big") + data)
        return reader, writer

    async def test_device_id_is_opt_in_bound_and_consumed_once(self):
        key = base64.b64encode(bytes(range(32))).decode()
        room = hashlib.sha256(bytes(range(32))).hexdigest()
        short = room[:10].upper()
        version = "foldreach/1"

        async def lookup(target=short, **extra):
            reader, _ = await self.register("joinID", room=target, protocol=version, **extra)
            return await read(reader)

        async def advertise(token=self.key, public=key, target=room):
            reader, writer = await self.register("hostID", token, target, protocol=version, publicKey=public)
            return await read(reader), writer

        unavailable = {"status": "unavailable"}
        waiting = {"status": "waiting"}
        for args in [("bad",), (self.key, "???"), (self.key, key, "1" * 64)]:
            self.assertEqual((await advertise(*args))[0], unavailable)
        regular, _ = await self.register("host", self.key, room)
        self.assertEqual(await read(regular), waiting)
        self.assertEqual(await lookup(), unavailable)
        qr, _ = await self.register("join", room=room)
        self.assertEqual(await read(qr), {"status": "paired"})
        status, writer = await advertise()
        self.assertEqual(status, waiting)
        self.assertEqual((await advertise())[0], unavailable)
        self.assertEqual(await lookup(short[:-1]), unavailable)
        self.assertEqual(await lookup(pair=room), unavailable)
        self.assertEqual(await lookup(), {"status": "paired", "publicKey": key})
        self.assertEqual(await lookup(), unavailable)
        status, writer = await advertise()
        self.assertEqual(status, waiting)
        qr, _ = await self.register("join", room=room)
        self.assertEqual(await read(qr), {"status": "paired"})
        self.assertEqual(await lookup(), unavailable)
        status, writer = await advertise()
        self.assertEqual(status, waiting)
        writer.close()
        await writer.wait_closed()
        await asyncio.sleep(0.05)
        self.assertEqual(await lookup(), unavailable)

    async def test_id_cannot_consume_online_grant_and_has_separate_rate_limit(self):
        room = "a" * 64
        online, _ = await self.register("online", self.online_proof(room), room)
        self.assertEqual(await read(online), {"status": "waiting"})
        self.coordinator.id_rate.limit = 1
        for _ in range(2):
            by_id, _ = await self.register("joinID", room=room[:10].upper(), protocol="foldreach/1")
            self.assertEqual(await read(by_id), {"status": "unavailable"})
        self.assertEqual(self.coordinator.limited, 1)
        saved, _ = await self.register("join", pair=room)
        self.assertEqual(await read(saved), {"status": "paired"})
        self.assertEqual((await read(online))["status"], "paired")

    async def test_protocol_version_is_explicit_and_unknown_versions_are_closed(self):
        valid, _ = await self.register("join", protocol="foldreach/1")
        self.assertEqual(await read(valid), {"status": "unavailable"})
        unknown, _ = await self.register("join", protocol="foldreach/2")
        with self.assertRaises(asyncio.IncompleteReadError):
            await read(unknown)

    async def test_match_once_and_forward_both_directions(self):
        host, sender = await self.register("host", self.key)
        self.assertEqual(await read(host), {"status": "waiting"})
        viewer, receiver = await self.register("join")
        self.assertEqual(await read(viewer), {"status": "paired"})
        allocation = await read(host)
        self.assertEqual(allocation["status"], "paired")
        self.assertEqual(allocation["server"], "turn.example.org")
        self.assertNotEqual(allocation["host"]["user"], allocation["viewer"]["user"])
        for result in [allocation["host"], allocation["viewer"]]:
            self.assertGreater(int(result["user"].split(":")[0]), time.time())
            signature = hmac.digest(b"s" * 32, result["user"].encode(), hashlib.sha1)
            self.assertEqual(result["password"], base64.b64encode(signature).decode())
        sender.write(b"\x01\x00abc")
        self.assertEqual(await asyncio.wait_for(viewer.readexactly(5), 1), b"\x01\x00abc")
        receiver.write(b"reply")
        self.assertEqual(await asyncio.wait_for(host.readexactly(5), 1), b"reply")
        extra, _ = await self.register("join")
        self.assertEqual(await read(extra), {"status": "unavailable"})
        receiver.close()
        self.assertEqual(await asyncio.wait_for(host.read(), 1), b"")

    async def test_deny_wrong_key_duplicate_and_malformed(self):
        for role, key, room in [("host", "bad", "1"*64), ("host", self.key, "bad"), ("other", None, "1"*64)]:
            reader, _ = await self.register(role, key, room)
            self.assertEqual(await read(reader), {"status": "unavailable"})
        first, _ = await self.register("host", self.key)
        self.assertEqual(await read(first), {"status": "waiting"})
        second, _ = await self.register("host", self.key)
        self.assertEqual(await read(second), {"status": "unavailable"})

    async def test_cancel_removes_waiter(self):
        host, writer = await self.register("host", self.key)
        self.assertEqual(await read(host), {"status": "waiting"})
        writer.close()
        await writer.wait_closed()
        await asyncio.sleep(0.05)
        reader, _ = await self.register("join")
        self.assertEqual(await read(reader), {"status": "unavailable"})

    async def test_relay_only_policy(self):
        self.coordinator.relay_only = True
        host, _ = await self.register("host", self.key)
        self.assertEqual(await read(host), {"status": "waiting"})
        guest, _ = await self.register("join")
        self.assertTrue((await read(host))["relayOnly"])
        self.assertEqual(await read(guest), {"status": "paired"})

    def online_proof(self, room):
        return hmac.digest(self.key.encode(), ("foldreach/online/v2/" + room).encode(), "sha256").hex()

    def pong(self, writer):
        data = json.dumps({"role": "pong"}).encode()
        writer.write(len(data).to_bytes(4, "big") + data)

    async def test_silent_host_expires_and_can_register_again(self):
        self.coordinator.heartbeat = 0.02
        self.coordinator.reply_limit = 0.04
        room = "7" * 64
        token = self.online_proof(room)
        host, _ = await self.register("online", token, room)
        self.assertEqual(await read(host), {"status": "waiting"})
        self.assertEqual(await read(host), {"status": "heartbeat"})
        await asyncio.sleep(0.12)
        self.assertNotIn(("online", room), self.coordinator.waiting)
        again, _ = await self.register("online", token, room)
        self.assertEqual(await read(again), {"status": "waiting"})

    async def test_join_during_heartbeat_does_not_forward_reply_to_peer(self):
        self.coordinator.heartbeat = 0.02
        pair = "8" * 64
        host, writer = await self.register("online", self.online_proof(pair), pair)
        self.assertEqual(await read(host), {"status": "waiting"})
        self.assertEqual(await read(host), {"status": "heartbeat"})
        viewer, _ = await self.register("join", pair=pair)
        await asyncio.sleep(0.01)
        self.pong(writer)
        self.assertEqual(await read(viewer), {"status": "paired"})
        self.assertEqual((await read(host))["status"], "paired")
        writer.write(b"hello")
        self.assertEqual(await asyncio.wait_for(viewer.readexactly(5), 1), b"hello")

    async def test_pair_scoped_online_host_presence_and_reconnection(self):
        self.coordinator.heartbeat = 0.03
        pair = "2" * 64
        token = self.online_proof(pair)
        # An access proof for a different pair must not register this room.
        bad, _ = await self.register("online", token, "3" * 64)
        self.assertEqual(await read(bad), {"status": "unavailable"})
        host, writer = await self.register("online", token, pair)
        self.assertEqual(await read(host), {"status": "waiting"})
        self.assertEqual(await read(host), {"status": "heartbeat"})
        self.pong(writer)
        for _ in range(2):
            status, _ = await self.register("presence", room=pair)
            self.assertEqual(await read(status), {"status": "online"})
        other, _ = await self.register("presence", room="3" * 64)
        self.assertEqual(await read(other), {"status": "unavailable"})
        visitor, out = await self.register("join", room="1" * 64, pair=pair)
        self.assertEqual(await read(visitor), {"status": "paired"})
        response = await read(host)
        while response["status"] == "heartbeat":
            self.pong(writer)
            response = await read(host)
        self.assertEqual(response["status"], "paired")
        out.write(b"first handshake")
        self.assertEqual(await asyncio.wait_for(host.readexactly(15), 1), b"first handshake")
        out.close()
        self.assertEqual(await asyncio.wait_for(host.read(), 1), b"")
        presence, _ = await self.register("presence", room=pair)
        self.assertEqual(await read(presence), {"status": "unavailable"})
        again, cancel = await self.register("online", token, pair)
        self.assertEqual(await read(again), {"status": "waiting"})
        cancel.close()
        await cancel.wait_closed()
        await asyncio.sleep(0.06)
        self.assertFalse(self.coordinator.waiting)

    async def test_online_rooms_and_manual_invitations_are_not_interchangeable(self):
        pair = "4" * 64
        host, _ = await self.register("online", self.online_proof(pair), pair)
        self.assertEqual(await read(host), {"status": "waiting"})
        wrong, _ = await self.register("join", room=pair)
        self.assertEqual(await read(wrong), {"status": "unavailable"})
        guest, _ = await self.register("join", room="2" * 64, pair="5" * 64)
        self.assertEqual(await read(guest), {"status": "unavailable"})
        status, _ = await self.register("presence", room=pair)
        self.assertEqual(await read(status), {"status": "online"})

    async def test_presence_never_confirms_manual_host(self):
        host, _ = await self.register("host", self.key)
        self.assertEqual(await read(host), {"status": "waiting"})
        status, _ = await self.register("presence")
        self.assertEqual(await read(status), {"status": "unavailable"})
        visitor, _ = await self.register("join", pair="e" * 64)
        self.assertEqual(await read(visitor), {"status": "paired"})
