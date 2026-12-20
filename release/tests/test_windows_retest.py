"""Exercise the standalone retest kit with small opaque fixtures."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/package-windows-retest.py"


class WindowsRetest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.script = self.root / "scripts" / SCRIPT.name
        self.script.parent.mkdir()
        self.script.write_bytes(SCRIPT.read_bytes())
        (self.root / "scripts/portable.py").write_bytes(SCRIPT.with_name("portable.py").read_bytes())
        self.base = "Foldreach-0.0.1-windows-"
        self.out = self.root / ("dist/" + self.base + "retest.zip")
        self.files = {
            "desktop/src/package.json": json.dumps({"version": "0.0.1"}).encode(),
            "scripts/test-windows-package.ps1": b"test",
            "scripts/qa/windows-video.cjs": b"video",
            "scripts/qa/windows-events.ps1": b"events",
            "scripts/qa/windows-retest.md": b"guide",
        }
        lines = []
        for arch in ("arm64", "x64"):
            name = "windows/" + self.base + arch + ".zip"
            data = arch.encode()
            self.files["dist/" + name] = data
            lines.append(f"{hashlib.sha256(data).hexdigest()}  {name}\n")
        self.files["dist/SHA256SUMS"] = "".join(lines).encode()
        for name, content in self.files.items():
            path = self.root / name
            path.parent.mkdir(exist_ok=True, parents=True)
            path.write_bytes(content)
        (self.root / "dist/windows/unrelated.txt").write_bytes(b"unrelated")

    def build(self):
        return subprocess.run([sys.executable, "-B", self.script], capture_output=True)

    def test_only_allowlisted_files_and_checksums(self):
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.out) as archive:
            self.assertEqual(sorted(archive.namelist()), sorted(self.files))
            for name, data in self.files.items():
                self.assertEqual(data, archive.read(name))
        token = hashlib.sha256(self.out.read_bytes()).hexdigest()
        self.assertEqual(self.out.with_suffix(".zip.sha256").read_text(), f"{token}  {self.out.name}\n")

    def test_kit_checksums_only_reference_the_two_files_in_the_kit(self):
        manifest = self.root / "dist/SHA256SUMS"
        manifest.write_bytes(manifest.read_bytes() + b"f" * 64 + b"  linux/other.deb\n")
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.out) as kit:
            self.assertEqual(kit.read("dist/SHA256SUMS"), self.files["dist/SHA256SUMS"])

    def test_ambiguous_checksums_rejected(self):
        manifest = self.root / "dist/SHA256SUMS"
        entry = "windows/" + self.base + "x64.zip"
        manifest.write_bytes(manifest.read_bytes() + b"f" * 64 + b"  " + entry.encode() + b"\n")
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.out.exists())

    def test_changed_package_fails_before_replacement(self):
        self.out.write_bytes(b"prior")
        (self.root / "dist/windows" / (self.base + "x64.zip")).write_bytes(b"bad")
        self.assertNotEqual(self.build().returncode, 0)
        self.assertEqual(self.out.read_bytes(), b"prior")
