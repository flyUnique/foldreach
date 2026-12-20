"""Use only temporary test keys. No SSH authentication, publishing, agent or network is needed."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

RELEASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(RELEASE))
import version


@unittest.skipUnless(shutil.which("ssh-keygen"), "OpenSSH is needed for detached signing")
class DeliverySignatures(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = {"PATH": os.environ["PATH"], "HOME": str(self.root)}
        self.key = self.root / "qa"
        self.public = self.root / "qa.pub"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-C", "test", "-N", "", "-f", self.key],
                       check=True, env=self.env, stdin=subprocess.DEVNULL)
        self.pin = subprocess.check_output(["ssh-keygen", "-l", "-E", "sha256", "-f", self.public],
                                           env=self.env, text=True).split()[1]
        self.base = "Foldreach-" + version.load()["version"]
        self.file = self.root / (self.base + "-selfhost.zip")
        with zipfile.ZipFile(self.file, "x") as archive:
            archive.writestr(self.file.stem + "/test", b"synthetic")
        self.signature = self.file.with_suffix(".zip.sig")

    def call(self, action, *, file=None, pin=None, success=True):
        command = [sys.executable, "-B", RELEASE / "delivery.py", action, file or self.file,
                   "--public-key", self.public, "--fingerprint", pin or self.pin]
        if action == "sign":
            command.extend(["--signing-key", self.key])
        result = subprocess.run(command, env=self.env, stdin=subprocess.DEVNULL, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stderr)
        self.assertNotIn(str(self.key).encode(), result.stdout + result.stderr)

    def test_sign_verify_and_tamper(self):
        self.call("sign")
        self.call("verify")
        original = self.signature.read_bytes()
        self.call("sign", success=False)
        self.assertEqual(self.signature.read_bytes(), original)
        self.call("verify", pin="SHA256:" + "a" * 43, success=False)
        substituted = self.root / (self.base + "-source.zip")
        shutil.copyfile(self.file, substituted)
        shutil.copyfile(self.signature, substituted.with_suffix(".zip.sig"))
        self.call("verify", file=substituted, success=False)
        with self.file.open("ab") as changed:
            changed.write(b"modified")
        self.call("verify", success=False)

    def test_refuse_bad_names_keys_and_links(self):
        other = self.root / "other.zip"
        shutil.copyfile(self.file, other)
        self.call("sign", file=other, success=False)
        self.call("sign", pin="SHA256:" + "b" * 43, success=False)
        self.assertFalse(self.signature.exists())
        self.signature.symlink_to(self.key)
        self.call("sign", success=False)
        self.call("verify", success=False)
        self.signature.unlink()
        self.public.write_bytes(self.public.read_bytes() * 2)
        self.call("sign", success=False)
        self.assertFalse(self.signature.exists())


if __name__ == "__main__":
    unittest.main()
