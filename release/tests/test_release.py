"""Offline contract checks. Never edit the checkout, contact a signing service or access a platform key."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import version
import windows


class Versions(unittest.TestCase):
    def test_all_sites_and_bump_in_an_isolated_tree(self):
        current = version.load()
        self.assertEqual(version.changes(version.ROOT, current, current), {})
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for item in [*version.FIELDS, *version.LABELS, version.VERSION_FILE, "release/version.py"]:
                target = root / item
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(version.ROOT / item, target)
            parts = list(version.validate(**current))
            parts[-1] += 1
            next_version = ".".join(map(str, parts))
            next_build = current["build"] + 1
            command = [sys.executable, "-B", root / "release/version.py", "--set", next_version, str(next_build)]
            subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
            target = version.load(root)
            self.assertEqual(target, dict(version=next_version, build=next_build))
            self.assertFalse(version.changes(root, target, target))
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertIn("web/src/ui/settings.tsx", version.LABELS)
            for item in version.LABELS:
                self.assertNotIn(current["version"], (root / item).read_text())

    def test_invalid_versions_and_builds(self):
        for wrong in ("1.0", "01.0.1", "255.256.0", "0.1.65536", "1.0.0-draft", "../1.0.0"):
            with self.assertRaises(ValueError):
                version.validate(wrong, 1)
        for build in (0, -1, 2100000001, True, "1", 1.5):
            with self.assertRaises(ValueError):
                version.validate("1.0.0", build)

    def test_distribution_config_has_no_default_server(self):
        self.assertEqual(json.loads((version.ROOT / "release/update-config.json").read_text()), {})


class WindowsPackages(unittest.TestCase):
    def test_zip_traversal_and_collision(self):
        for names in (["Foldreach/../escape"], ["Foldreach/Data", "Foldreach/data"],
                      ["C:/Foldreach/App"], ["Foldreach/file:stream"], ["Foldreach/dir/file."],
                      ["Foldreach/AUX.txt"], ["Foldreach/secret.pfx"]):
            with tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                with zipfile.ZipFile(root / "bad.zip", "w") as archive:
                    for name in names:
                        archive.writestr(name, b"fixture")
                with self.assertRaisesRegex(ValueError, "Unsafe ZIP member"):
                    windows.unpack(root / "bad.zip", root, version.load()["version"], "x64")
                self.assertFalse((root / "escape").exists())

    def test_stable_distinct_product_codes(self):
        self.assertEqual(windows.guid("1.0.0/x64"), windows.guid("1.0.0/x64"))
        self.assertNotEqual(windows.guid("1.0.0/x64"), windows.guid("1.0.1/x64"))
        self.assertNotEqual(windows.guid("1.0.0/x64"), windows.guid("1.0.0/arm64"))


class SigningGuards(unittest.TestCase):
    def test_incomplete_signing_options_fail_before_accessing_any_keys(self):
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder) / "output"
            for command in [
                ["apple.py", "macos", out, "--notary-profile", "invalid"],
                ["apple.py", "macos", out, "--identity", "-"],
                ["apple.py", "ios", out, "--method", "app-store-connect"],
                ["apple.py", "ios", out, "--team", "invalid"],
                ["mobile.py", "android", out, "--alias", "only"],
                ["mobile.py", "harmonyos", out, "--sha256", "invalid"],
                ["windows.py", folder, out, "--timestamp-url", "http://invalid"],
            ]:
                result = subprocess.run([sys.executable, "-B", version.ROOT / "release" / command[0], *command[1:]],
                                        capture_output=True, stdin=subprocess.DEVNULL)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(out.exists())


if __name__ == "__main__":
    unittest.main()
