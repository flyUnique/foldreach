"""Exercise offline image validation with synthetic two-platform, single-layer images and no Docker socket."""
import hashlib
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import images


class RuntimeImages(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.ids = {}
        self.layers = {}
        index = []
        for arch in images.ARCHES:
            self.layers[arch] = self.add({"synthetic_layer": arch})
            self.ids[arch] = self.add({"os": "linux", "architecture": arch,
                                        "rootfs": {"diff_ids": [self.layers[arch]]}})
            manifest = self.add({"config": {"digest": self.ids[arch]}, "layers": [{"digest": self.layers[arch]}]})
            index.append({"platform": {"architecture": arch, "os": "linux"}, "digest": manifest})
        fixture = patch.object(images, "IMAGES", {"fixture": "example@" + self.add({"manifests": index})})
        fixture.start()
        self.addCleanup(fixture.stop)

    def add(self, value):
        data = json.dumps(value).encode()
        key = hashlib.sha256(data).hexdigest()
        (self.root / key).write_bytes(data)
        return "sha256:" + key

    def test_all_platforms_checked_even_on_single_arch_host(self):
        images.check(self.root)
        extra = self.root / "unexpected"
        extra.write_bytes(b"x")
        with self.assertRaises(ValueError):
            images.check(self.root)
        extra.unlink()
        layer = self.root / self.layers["amd64"].split(":")[1]
        layer.write_bytes(b"corrupt")
        with self.assertRaises(ValueError):
            images.check(self.root)

    def test_reject_remote_engine_before_image_access(self):
        commands = []

        def remote(*command):
            commands.append(command[0])
            return "tcp://example.invalid"

        with self.assertRaises(ValueError):
            images.installed(remote, load=True, directory=self.root)
        self.assertEqual(commands, ["context"])

    def test_wrong_existing_tag_is_never_overwritten(self):
        calls = []

        def wrong(*command):
            calls.append(command[:2])
            if command[:2] == ("image", "inspect"):
                return json.dumps([{"Architecture": "amd64", "Os": "linux"}])
            return {"context": "unix:///test", "version": "arm64", "image": "exists"}[command[0]]

        with self.assertRaises(ValueError):
            images.installed(wrong, load=True, directory=self.root)
        self.assertNotIn(("image", "load"), calls)
        self.assertNotIn(("image", "tag"), calls)

    def test_only_selected_arch_loaded_and_checked(self):
        for arch in images.ARCHES:
            with self.subTest(arch=arch):
                tag = "foldreach-local/fixture:sha256-" + self.ids[arch].split(":")[1]
                loads = []

                def engine(*command):
                    if command[0] == "context":
                        return "unix:///test"
                    if command[0] == "version":
                        return arch
                    self.assertEqual(command[0], "image")
                    if command[1] == "ls":
                        self.assertIn("reference=" + tag, command)
                        return "exists" if loads else ""
                    if command[1] == "load":
                        with tarfile.open(command[-1]) as archive:
                            content = json.load(archive.extractfile("manifest.json"))[0]
                            self.assertEqual(content["RepoTags"], [tag])
                            self.assertEqual(content["Config"], self.ids[arch].split(":")[1])
                            self.assertEqual(content["Layers"], [self.layers[arch].split(":")[1]])
                            self.assertEqual(len(archive.getnames()), 3)
                        loads.append(arch)
                        return ""
                    self.assertEqual(command[1:], ("inspect", tag))
                    return json.dumps([{"Architecture": arch, "Os": "linux", "Id": self.ids[arch],
                                        "RootFS": {"Layers": [self.layers[arch]]}}])

                for _ in range(2):
                    self.assertEqual(images.installed(engine, load=True, directory=self.root), {"fixture": tag})
                self.assertEqual(loads, [arch])


if __name__ == "__main__":
    unittest.main()
