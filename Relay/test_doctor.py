"""The on-site deployment check must work without user credentials or a host listener."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import doctor


class DeploymentCheck(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.app = self.root / "Relay"
        self.app.mkdir()
        self.gateway = self.root / "dist/gateway/foldreach-gateway-linux-arm64"
        self.gateway.parent.mkdir(parents=True)
        self.gateway.write_text("fixture")
        self.gateway.chmod(0o755)
        self.calls = []
        self.identity = "a" * 64
        self.network = "none"
        self.reply = "OK"
        self.secret = None

    def docker(self, *args):
        self.calls.append(args)
        if args[0] == "run":
            self.assertIn("--pull=never", args)
            self.assertIn("--read-only", args)
            self.assertFalse(any(item.startswith(("-p", "--publish", "--privileged")) for item in args))
            if "-d" in args:
                self.assertIn("--network=none", args)
                mount = next(item for item in args if item.endswith(":/run/turn-secret:ro"))
                self.secret = Path(mount.split(":")[0])
                self.assertEqual(self.secret.stat().st_mode & 0o777, 0o600)
                self.assertNotIn(self.secret.read_text(), " ".join(args))
                return self.identity
            self.assertIn("--network=container:" + self.identity, args)
            return self.reply
        if args[0] == "inspect":
            return self.network
        if args[:2] == ("container", "rm"):
            self.assertEqual(args[-1], self.identity)
            return self.identity
        self.fail("unexpected Docker command")

    def exercise(self):
        with patch.object(doctor, "ROOT", self.root):
            doctor.exercise(self.docker, "arm64", {"turn": "turn-image", "python": "python-image"})

    def test_success_removes_secret_and_only_its_container(self):
        self.exercise()
        self.assertEqual(self.calls[-1][:2], ("container", "rm"))
        self.assertFalse(self.secret.exists())

    def test_failed_probe_still_cleans_up_and_refuses_any_other_network(self):
        self.reply = "unexpected"
        with self.assertRaises(ValueError):
            self.exercise()
        self.assertEqual(self.calls[-1][:2], ("container", "rm"))
        self.assertFalse(self.secret.exists())
        self.network = "host"
        self.calls.clear()
        with self.assertRaises(ValueError):
            self.exercise()
        self.assertEqual(sum(item[0] == "run" for item in self.calls), 1)
        self.assertFalse(self.secret.exists())

    def test_missing_or_replaced_gateway_fails_before_docker(self):
        self.gateway.unlink()
        self.gateway.symlink_to(self.app)
        with self.assertRaises(ValueError):
            self.exercise()
        self.assertEqual(self.calls, [])
