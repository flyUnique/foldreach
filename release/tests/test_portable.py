"""The exported web, mini program and Windows ZIPs must not depend on their builder's workspace."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/portable.py"


class PortableTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        self.root = directory / "input"
        self.root.mkdir()
        self.out = directory / "test.zip"
        for item in ("a.js", "b.exe"):
            (self.root / item).write_bytes(b"fixture")

    def pack(self, *files):
        return subprocess.run([sys.executable, "-B", SCRIPT, self.root, self.out, *files], capture_output=True)

    def test_deterministic_stamps_order_modes_and_no_stale_entries(self):
        self.assertEqual(self.pack("b.exe", "a.js").returncode, 0)
        prior = self.out.read_bytes()
        os.utime(self.root / "a.js", (1, 1))
        (self.root / "a.js").chmod(0o600)
        self.assertEqual(self.pack("a.js", "b.exe").returncode, 0)
        self.assertEqual(self.out.read_bytes(), prior)
        self.assertEqual(self.pack("b.exe").returncode, 0)
        with zipfile.ZipFile(self.out) as archive:
            self.assertEqual(archive.namelist(), ["b.exe"])
            self.assertEqual(archive.getinfo("b.exe").external_attr >> 16, 0o100755)

    def test_refuse_unsafe_selection_and_preserve_previous_output(self):
        self.out.write_bytes(b"original")
        (self.root / "link").symlink_to("a.js")
        for names in [("../test.zip",), ("a.js", "a.js"), ("link",), ("absent",), ("../input/a.js",)]:
            self.assertNotEqual(self.pack(*names).returncode, 0)
            self.assertEqual(self.out.read_bytes(), b"original")
