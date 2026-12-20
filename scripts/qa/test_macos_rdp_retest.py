import argparse
import json
import socket
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch
import importlib.util


SCRIPT = Path(__file__).with_name("macos-rdp-retest.py")
SPEC = importlib.util.spec_from_file_location("macos_rdp_retest", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class MacOSRDPTest(unittest.TestCase):
    def test_private_ipv4_and_uri(self):
        self.assertTrue(MODULE.is_private_ipv4("192.168.1.20"))
        self.assertTrue(MODULE.is_private_ipv4("100.64.1.20"))
        self.assertFalse(MODULE.is_private_ipv4("127.0.0.1"))
        self.assertFalse(MODULE.is_private_ipv4("8.8.8.8"))
        uri = MODULE.rdp_uri("192.168.1.20", 3389)
        self.assertEqual(uri, "rdp://full%20address=s%3A192.168.1.20%3A3389")
        self.assertTrue(MODULE.valid_rdp_uri(uri, "192.168.1.20", 3389))
        self.assertFalse(MODULE.valid_rdp_uri(uri, "192.168.1.21", 3389))

    def test_client_priority_and_no_credentials(self):
        clients = {
            "microsoft-remote-desktop": MODULE.Client("microsoft-remote-desktop", Path("/Applications/Microsoft Remote Desktop.app")),
            "windows-app": MODULE.Client("windows-app", Path("/Applications/Windows App.app")),
            "freerdp": MODULE.Client("freerdp", Path("/opt/homebrew/bin/xfreerdp")),
        }
        self.assertEqual(MODULE.choose_client(clients, "auto").kind, "microsoft-remote-desktop")
        self.assertEqual(MODULE.choose_client(clients, "freerdp").kind, "freerdp")

        spawned = {}

        class FakeProcess:
            pid = 123

            def poll(self):
                return 0

            def terminate(self):
                spawned["terminated"] = True

        def fake_launch(client, host, port, uri):
            spawned.update(client=client.kind, host=host, port=port, uri=uri)
            return FakeProcess()

        args = argparse.Namespace(
            host="192.168.1.20", port=3389, client="freerdp", connect=True,
            interactive=False, keep_open=False, wait_seconds=0, timeout=1,
            report=None,
        )
        with patch.object(MODULE, "_has_established_socket", return_value=None):
            code, report = MODULE.run(
                args, clients=clients,
                probe=lambda host, port, timeout: {
                    "tcp_reachable": True, "x224_valid": True, "response_bytes": 19, "error": None
                },
                launcher=fake_launch, sleeper=lambda seconds: None,
            )
        self.assertEqual(code, 1)
        self.assertEqual(spawned["uri"], "rdp://full%20address=s%3A192.168.1.20%3A3389")
        self.assertNotIn("password", json.dumps(spawned).lower())
        self.assertEqual(report["error"], "lsof_unavailable")

    def test_mdfind_client_detection_keeps_only_app_bundle(self):
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder) / "Windows App.app"
            app.mkdir()
            calls = []

            def fake_run(command):
                calls.append(command)
                if "windowsapp" in command[-1]:
                    return MODULE.subprocess.CompletedProcess(command, 0, f"{app}\n", "")
                return MODULE.subprocess.CompletedProcess(command, 0, "", "")

            with patch.object(MODULE.shutil, "which", return_value="/usr/bin/mdfind"), \
                    patch.object(MODULE, "_quiet_run", side_effect=fake_run):
                found = MODULE._app_from_mdfind(("com.microsoft.windowsapp",))
            self.assertEqual(found, app)
            self.assertEqual(calls[0][-1], 'kMDItemCFBundleIdentifier == "com.microsoft.windowsapp"c')

    def test_bundled_freerdp_detection_uses_foldreach_bundle(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / "Foldreach.app"
            executable = root / "Contents/Helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
            executable.parent.mkdir(parents=True)
            executable.write_bytes(b"#! /bin/sh\n")
            executable.chmod(0o700)
            with patch.dict(MODULE.os.environ, {"FOLDREACH_APP_BUNDLE": str(root)}, clear=False):
                found = MODULE._bundled_freerdp()
            self.assertEqual(found, executable)
            self.assertEqual(MODULE.choose_client(
                {"bundled-freerdp": MODULE.Client("bundled-freerdp", executable)}, "auto"
            ).kind, "bundled-freerdp")

    def test_report_is_mode_six_hundred(self):
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / "report.json"
            MODULE._write_report(target, {"status": "passed"})
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(target.read_text()), {"status": "passed"})

    def test_x224_probe_sends_a_bounded_request_and_accepts_rdp_response(self):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        port = listener.getsockname()[1]
        received = []

        def serve():
            with listener:
                connection, _ = listener.accept()
                with connection:
                    received.append(connection.recv(64))
                    connection.sendall(b"\x03\x00\x00\x0b\x06\xd0\x00\x00\x12\x34\x00")

        worker = threading.Thread(target=serve)
        worker.start()
        result = MODULE.probe_rdp("127.0.0.1", port, 1)
        worker.join(timeout=2)
        self.assertEqual(received, [MODULE.RDP_X224_REQUEST])
        self.assertTrue(result["tcp_reachable"])
        self.assertTrue(result["x224_valid"])

    @patch.object(MODULE.platform, "system", return_value="Darwin")
    def test_probe_only_success(self, _system):
        args = argparse.Namespace(
            host="10.0.0.8", port=3389, client="auto", connect=False,
            interactive=False, keep_open=False, wait_seconds=0, timeout=1,
            report=None,
        )
        clients = {"microsoft-remote-desktop": None, "windows-app": None,
                   "freerdp": MODULE.Client("freerdp", Path("/usr/local/bin/xfreerdp"))}
        code, report = MODULE.run(
            args, clients=clients,
            probe=lambda host, port, timeout: {
                "tcp_reachable": True, "x224_valid": True, "response_bytes": 19, "error": None
            },
        )
        self.assertEqual(code, 0)
        self.assertEqual(report["status"], "passed")
        self.assertTrue(report["uri_valid"])


if __name__ == "__main__":
    unittest.main()
