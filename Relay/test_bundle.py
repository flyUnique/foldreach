"""Release staging must not traverse local deployment inputs or execute the payload."""

import hashlib
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parent


class BundleTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.stage = self.root / "package" / "Relay"
        self.marker = secrets.token_hex(32)
        self.run_tool(SOURCE, "--output", self.stage)

    def run_tool(self, root, *args, success=True):
        result = subprocess.run([sys.executable, "-B", root / "bundle.py", *args], timeout=10, capture_output=True,
                                env={"PATH": os.environ["PATH"]}, cwd=self.root)
        self.assertEqual(result.returncode == 0, success, result.stderr.decode())
        self.assertNotIn(self.marker.encode(), result.stdout + result.stderr)

    def test_clean_runtime_can_verify_without_checkout_or_writes(self):
        self.assertTrue((self.stage / "compose.gateway.yaml").is_file())
        self.assertTrue((self.stage / "panel/index.html").is_file())
        self.assertFalse(any(self.stage.glob("test*")))
        self.assertFalse((self.stage / "__pycache__").exists())
        files = {path: path.stat().st_mtime_ns for path in self.stage.rglob("*")}
        self.run_tool(self.stage, "--check")
        self.assertEqual(files, {path: path.stat().st_mtime_ns for path in self.stage.rglob("*")})
        self.run_tool(SOURCE, "--output", self.stage, success=False)
        home = self.root / "center"
        subprocess.run([sys.executable, "-B", self.stage / "ops.py", "init", home,
                        self.stage / "deploy/center.example.json"], check=True, cwd=self.root, capture_output=True)
        self.assertEqual((home / "keys/host-token").stat().st_mode & 0o777, 0o600)
        self.run_tool(self.stage, "--check")
        (self.stage / "panel/index.html").write_text("damaged")
        self.run_tool(self.stage, "--check", success=False)

    def test_staging_ignores_local_state_and_rejects_links_and_filled_examples(self):
        original = self.stage / "server.py"
        digest = hashlib.sha256(original.read_bytes()).digest()
        (self.stage / ".env").write_text(self.marker)
        for folder in ("keys", "state", "tls"):
            (self.stage / folder).mkdir()
            (self.stage / folder / "placeholder").write_text(self.marker)
        self.run_tool(self.stage, "--check", success=False)
        clean = self.root / "clean"
        self.run_tool(self.stage, "--output", clean)
        self.assertEqual(hashlib.sha256((clean / "server.py").read_bytes()).digest(), digest)
        self.assertFalse(any((clean / name).exists() for name in ("keys", "tls", ".env", "state")))
        self.run_tool(clean, "--check")
        example = clean / ".env.example"
        example.write_text(example.read_text().replace("HOST_TOKEN=", "HOST_TOKEN=" + self.marker))
        self.run_tool(clean, "--output", self.root / "bad", success=False)
        shutil.copy(self.stage / ".env.example", example)
        asset = clean / "panel/app.js"
        asset.unlink()
        asset.symlink_to(self.stage / ".env")
        self.run_tool(clean, "--output", self.root / "link", success=False)
        self.assertFalse((self.root / "link").exists())
