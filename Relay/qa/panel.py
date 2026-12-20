"""Ephemeral local fixtures for the browser checks. No deployment or user files."""

import asyncio
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from admin import Admin
from center import Center
from server import Coordinator, send, registration


def digest(name):
    return hashlib.sha256(("synthetic/" + name).encode()).hexdigest()


async def seed(service, endpoint, sockets):
    for index, (platform, name, label, team, cap) in enumerate((
        ("linux", "构建主机", "夜间构建", "研发", "blocked"),
        ("windows", "演示机", "门店演示", "运营", "control"),
        ("macos", "设计工作站", "界面复核", "设计", "view"),
        ("windows", "测试终端", "版本验收", "研发", "control"),
        ("macos", "共享 Mac", "移动办公", "设计", "control"),
    )):
        room = digest(label)
        token = hmac.digest(service.token.encode(), ("foldreach/online/v2/" + room).encode(), "sha256").hex()
        grant = dict(room=room, token=token, managed=True, hostID=digest(name),
                     viewerID=digest("合成控制端" + str(index % 3)), platform=platform)
        reader, writer = await asyncio.open_connection(*endpoint)
        sockets.append(writer)
        await send(writer, role="online", **grant)
        assert (await registration(reader))["managed"]
        snapshot = await service.center.snapshot()
        record = next(item for item in snapshot["grants"] if item["hostID"] == digest(name))
        await service.center.edit("devices", digest(name), dict(revision=1, label=name, group=team))
        await service.center.edit("grants", record["id"], dict(revision=1, label=label, group=team, cap=cap))
        if index == 1:
            writer.close()
            await writer.wait_closed()


async def run(directory):
    center = await Center.open(directory)
    service = Coordinator(secrets.token_hex(32), "turn.example.org", secrets.token_hex(32), center=center,
                          turn_hosts=["east.example.org", "west.example.org"])
    service.pool.health.update({"east.example.org": True, "west.example.org": False})
    service.heartbeat = 120
    admin = Admin(service, os.environ["ADMIN_TOKEN"])
    http = await admin.listen(0)
    listener = await asyncio.start_server(service.connect, "127.0.0.1", 0)
    sockets = []
    try:
        print("http://127.0.0.1:" + str(http.sockets[0].getsockname()[1]), flush=True)
        command = await asyncio.to_thread(sys.stdin.readline)
        if command.strip() == "seed":
            await seed(service, listener.sockets[0].getsockname(), sockets)
            print("ready", flush=True)
            await asyncio.to_thread(sys.stdin.readline)
    finally:
        for writer in sockets:
            writer.close()
            await writer.wait_closed()
        listener.close()
        http.close()
        await service.shutdown()
        await admin.shutdown()
        await listener.wait_closed()
        await http.wait_closed()
        await center.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        asyncio.run(run(Path(directory)))
