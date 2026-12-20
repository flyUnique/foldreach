"""Recovery must keep restrictions even across backup gaps and failed starts."""

import asyncio
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import unittest

from center import Center
from test_managed import ManagedClients


class ReviewTests(ManagedClients):
    async def test_recovery_holds_new_enrollments_for_review(self):
        await self.close_clients()
        await self.center.close()
        self.center = await Center.open(self.state, default_cap="blocked")
        self.addAsyncCleanup(self.center.close)
        self.sockets = []
        await self.start_clients(center=self.center)
        before = self.center.version
        self.assertEqual(await self.ask(**self.managed()), {"status": "unavailable"})
        self.assertNotEqual(before, self.center.version)
        entry = (await self.center.snapshot())["grants"][0]
        self.assertEqual(entry["cap"], "blocked")
        await self.change("grants", entry, cap="view")
        await self.register()
        self.assertEqual((await self.ask(**self.managed("policy")))["access"], "view")


class OpsTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.home = self.root / "main"
        self.copy = self.root / "replica"
        self.config = Path(__file__).with_name("deploy") / "center.example.json"
        self.backup = self.root / "backup.sqlite3"

    async def run_cli(self, *args, ok=True):
        result = await asyncio.to_thread(
            subprocess.run, [sys.executable, "-B", "-W", "error", Path(__file__).with_name("ops.py"), *args],
            capture_output=True, env={"PATH": os.environ["PATH"]}, timeout=8)
        self.assertEqual(result.returncode == 0, ok, result.stderr.decode())
        return result.stdout + result.stderr

    async def test_backup_restore_is_verified_non_destructive_and_quarantined(self):
        await self.run_cli("init", self.home, self.config)
        await self.run_cli("init", self.copy, self.config)
        original = await Center.open(self.home / "state")
        self.addAsyncCleanup(original.close)
        grant = original.identify(dict(hostID="a"*64, viewerID="b"*64, room="c"*64, platform="windows"))
        self.assertEqual(await original.check(grant, "online", object()), "control")
        await original.edit("grants", grant.id, dict(label="测试", revision=1, cap="control"))
        await self.run_cli("backup", self.home, self.backup)
        digest = hashlib.sha256(self.backup.read_bytes()).digest()
        self.assertEqual(self.backup.stat().st_mode & 0o777, 0o600)
        await self.run_cli("verify", self.backup)
        await self.run_cli("backup", self.home, self.backup, ok=False)
        await self.run_cli("restore", self.home, self.backup, ok=False)
        await self.run_cli("restore", self.copy, self.backup)
        await self.run_cli("restore", self.copy, self.backup, ok=False)
        self.assertEqual(hashlib.sha256(self.backup.read_bytes()).digest(), digest)
        self.assertEqual(json.loads((self.copy / "config.json").read_text())["DEFAULT_CAP"], "blocked")
        restored = await Center.open(self.copy / "state")
        self.addAsyncCleanup(restored.close)
        new_entry = (await restored.snapshot())["grants"][0]
        self.assertEqual(new_entry["label"], "测试")
        self.assertEqual(new_entry["effective"], "blocked")
        self.assertEqual((await original.snapshot())["grants"][0]["effective"], "control")
        self.backup.write_bytes(b"corrupt")
        await self.run_cli("verify", self.backup, ok=False)

    async def test_disjoint_secrets_and_operator_errors_do_not_expose_them(self):
        result = await self.run_cli("init", self.home, self.config)
        keys = self.home / "keys"
        secret = keys / "turn-secret"
        values = [file.read_bytes().strip() for file in keys.iterdir()]
        self.assertEqual(len(set(values)), 4)
        for value in values:
            self.assertNotIn(value, result)
            self.assertNotIn(value, (self.home / "config.json").read_bytes())
        turn_config = self.config.with_name("turn.example.json")
        await self.run_cli("init", self.copy, turn_config, ok=False)
        await self.run_cli("init", self.copy, turn_config, "--turn-secret-file", secret)
        self.assertEqual([item.name for item in (self.copy / "keys").iterdir()], ["turn-secret"])
        self.assertEqual((self.copy / "keys" / "turn-secret").read_bytes(), secret.read_bytes())
        await self.run_cli("init", self.home, self.config, ok=False)
        bad = self.root / "invalid.json"
        marker = secrets.token_hex(32)
        bad.write_text(json.dumps({"ROLE": "center", "ADMIN_TOKEN": marker}))
        failure = await self.run_cli("init", self.root / "bad", bad, ok=False)
        self.assertNotIn(marker.encode(), failure)

    async def test_refuse_missing_enrolled_state(self):
        path = self.root / "state"
        catalog = await Center.open(path)
        await catalog.close()
        (path / "center.sqlite3").rename(path / "moved")
        with self.assertRaises(ValueError):
            await Center.open(path)
        self.assertFalse((path / "center.sqlite3").exists())
