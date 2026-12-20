import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

RELEASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(RELEASE))
import preflight


class ReadOnlyPreflight(unittest.TestCase):
    def invoke(self, *arguments, env=None):
        return subprocess.run([sys.executable, "-B", RELEASE / "preflight.py", *arguments],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env or {})

    def test_no_secrets_or_platform_access_required(self):
        result = self.invoke("--json")
        self.assertEqual(result.returncode, 0)
        status = json.loads(result.stdout)
        self.assertEqual(status["summary"], {"configured": 0, "invalid": 0, "missing": 27})
        self.assertEqual(len(status["targets"]), 12)
        self.assertEqual(self.invoke("--target", "center", "--strict").returncode, 1)

    def test_no_values_in_output_or_errors(self):
        env = {"APPLE_TEAM_ID": "A1B2C3D4E5", "MAC_SIGN_IDENTITY": "Developer ID Application: Hidden (A1B2C3D4E5)",
               "MAC_NOTARY_PROFILE": "HiddenProfile", "WECHAT_ORIGIN": "https://private.invalid",
               "WINDOWS_CERT_SHA256": "8" * 64, "UPDATE_PRIVATE_PEM": "/private/HiddenFixture",
               "GATEWAY_ORIGIN": "https://[malformed", "HOST_TOKEN": "HiddenToken", "TURN_SECRET": "HiddenSecret"}
        for options in [(), ("--json",), ("--strict",), ("--target", "HiddenCredential")]:
            result = self.invoke(*options, env=env)
            for sensitive in [*env.values(), "Hidden"]:
                self.assertNotIn(sensitive, result.stdout + result.stderr)
        selected = self.invoke("--target", "macos", "--target", "ios", "--json", "--strict", env=env)
        self.assertEqual(selected.returncode, 0)
        self.assertEqual(json.loads(selected.stdout)["summary"]["configured"], 3)

    def test_declarations_do_not_probe_files_network_or_credential_tools(self):
        env = {"FOLDREACH_CENTER_HOME": "/does-not-exist", "HARMONY_P12": "/only-a-name.p12",
               "FOLDREACH_UPDATE_CONFIG": "/public.json", "TURN_HOST": "mesh.invalid"}
        with patch("builtins.open", side_effect=AssertionError), patch("os.stat", side_effect=AssertionError), \
             patch("os.lstat", side_effect=AssertionError), patch("socket.socket", side_effect=AssertionError), \
             patch("subprocess.Popen", side_effect=AssertionError):
            status = preflight.report(preflight.TARGETS, env, False)
        self.assertEqual(status["summary"]["configured"], 4)

    def test_gateway_ca_is_optional_and_checked_without_reading(self):
        env = {"GATEWAY_ORIGIN": "https://control.example.org", "GATEWAY_MESH": "desk.example.org"}
        def status():
            return preflight.report(["gateway"], env, True)["summary"]
        self.assertEqual(status()["configured"], 2)
        with tempfile.TemporaryDirectory() as folder:
            cert = Path(folder) / "coordinator.crt"
            env["GATEWAY_CA_FILE"] = str(cert)
            self.assertEqual(status()["missing"], 1)
            cert.write_text("fixture")
            cert.chmod(0o644)
            with patch("builtins.open", side_effect=AssertionError), patch("io.open", side_effect=AssertionError):
                self.assertEqual(status()["configured"], 3)
            if os.name == "posix":
                cert.chmod(0o666)
                self.assertEqual(status()["invalid"], 1)
                cert.chmod(0o600)
                self.assertEqual(status()["invalid"], 1)
            env["GATEWAY_CA_FILE"] = str(cert.with_suffix(".key"))
            self.assertEqual(status()["invalid"], 1)

    def test_invalid_urls_aliases_and_unc_paths_are_rejected(self):
        candidates = {"GATEWAY_ORIGIN": "https://user:password@gateway.invalid",
                      "WECHAT_ORIGIN": "https://control.invalid:443", "WINDOWS_PFX": "//server/share/key.pfx",
                      "DELIVERY_KEY_FINGERPRINT": "SHA256:too-short", "ANDROID_ALIAS": "-bad", "MAC_SIGN_IDENTITY": "-", "WECHAT_APP_ID": "touristappid"}
        result = self.invoke("--strict", "--json", env=candidates)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(json.loads(result.stdout)["summary"]["invalid"], len(candidates))

    @unittest.skipUnless(os.name == "posix", "The managed relay requires a POSIX host")
    def test_metadata_never_opens_a_secret_or_creates_files(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            keys = home / "keys"
            keys.mkdir(mode=0o700)
            for file in [keys / "turn-secret", home / "config.json"]:
                file.write_text("not a real credential")
                file.chmod(0o600)
            before = {item: item.stat() for item in home.rglob("*")}
            env = {"FOLDREACH_TURN_HOME": folder}
            with patch("builtins.open", side_effect=AssertionError), patch("io.open", side_effect=AssertionError), \
                 patch("socket.socket", side_effect=AssertionError), patch("subprocess.Popen", side_effect=AssertionError):
                status = preflight.report(["turn"], env, True)
            self.assertEqual(status["summary"]["configured"], 4)
            self.assertEqual(before, {item: item.stat() for item in home.rglob("*")})
            (keys / "turn-secret").chmod(0o644)
            self.assertEqual(preflight.report(["turn"], env, True)["summary"]["invalid"], 1)
            (keys / "turn-secret").unlink()
            self.assertEqual(preflight.report(["turn"], env, True)["summary"]["missing"], 1)
            (keys / "turn-secret").symlink_to(home / "config.json")
            self.assertEqual(preflight.report(["turn"], env, True)["summary"]["invalid"], 1)


if __name__ == "__main__":
    unittest.main()
