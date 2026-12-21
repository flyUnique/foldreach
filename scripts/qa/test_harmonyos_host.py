#!/usr/bin/env python3
"""Static and package-independent checks for the HarmonyOS shared host."""

import json
import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
MODULE = ROOT / "harmonyos/entry/src/main/module.json5"
SYSTEM_MODULE = ROOT / "harmonyos/entry/src/main/module.system.json5"
BRIDGE = ROOT / "harmonyos/entry/src/main/ets/Bridge.ets"
TRANSPORT = ROOT / "harmonyos/entry/src/main/ets/network/Transport.ets"
SYSTEM_BUILD = ROOT / "scripts/build-harmonyos-system-control.sh"


class HarmonyHostChecks(unittest.TestCase):
    def test_normal_package_does_not_request_system_input(self):
        module = json.loads(MODULE.read_text())
        permissions = {item["name"] for item in module["module"]["requestPermissions"]}
        self.assertNotIn("ohos.permission.CONTROL_DEVICE", permissions)

    def test_system_variant_has_a_declared_in_use_permission(self):
        module = json.loads(SYSTEM_MODULE.read_text())
        permissions = {item["name"]: item for item in module["module"]["requestPermissions"]}
        control = permissions["ohos.permission.CONTROL_DEVICE"]
        self.assertTrue(control["reason"].startswith("$string:"))
        self.assertEqual(control["usedScene"]["abilities"], ["EntryAbility"])
        self.assertEqual(control["usedScene"]["when"], "inuse")

    def test_system_build_restores_the_normal_manifest(self):
        script = SYSTEM_BUILD.read_text()
        self.assertIn("trap restore EXIT", script)
        self.assertIn("cp \"$variant\" \"$module\"", script)
        self.assertIn("./scripts/build-harmonyos.sh", script)

    def test_lock_and_background_cleanup_are_native_authoritative(self):
        source = BRIDGE.read_text()
        for marker in (
            "power.isActive()",
            "screenLock.isScreenLocked()",
            "pollDeviceState",
            "stopHostSessions",
            "releaseHost",
            "this.connections.forEach((link: Transport) => link.close())",
            "this.stopHostSessions();",
            "inputQueue: Promise.resolve()",
        ):
            self.assertIn(marker, source)

    def test_display_and_network_capabilities_are_checked(self):
        bridge = BRIDGE.read_text()
        transport = TRANSPORT.read_text()
        for marker in ("display.getAllDisplays()", "displayIndex", "densityDPI", "request.displays"):
            self.assertIn(marker, bridge)
        for marker in ("getAllNetsSync", "getConnectionPropertiesSync", "bindSocket", "sameSubnet"):
            self.assertIn(marker, transport)


if __name__ == "__main__":
    unittest.main()
