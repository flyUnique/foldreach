#!/usr/bin/env python3
"""Check and optionally load the two pinned Linux runtimes. Never pull, push, start or replace images."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / "runtime"
IMAGES = {
    "python": "python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36",
    "turn": "coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93",
}
ARCHES = ("arm64", "amd64")


def require(ok):
    if not ok:
        raise ValueError("Unexpected runtime data")


def key(digest):
    require(re.fullmatch("sha256:[0-9a-f]{64}", digest))
    return digest[7:]


def checked(data, digest):
    require(hashlib.sha256(data).hexdigest() == key(digest))
    return data


def runtime(arch, read):
    """The pinned index authenticates each platform manifest, config and compressed layer."""
    require(arch in ARCHES)
    for name, ref in IMAGES.items():
        index = json.loads(read(ref.split("@")[1]))
        matches = [record for record in index["manifests"]
                   if record["platform"]["architecture"] == arch and record["platform"]["os"] == "linux"]
        require(len(matches) == 1)
        manifest = json.loads(read(matches[0]["digest"]))
        config_id = manifest["config"]["digest"]
        config = json.loads(read(config_id))
        layers = [part["digest"] for part in manifest["layers"]]
        require(config["architecture"] == arch and config["os"] == "linux" and
                len(layers) == len(config["rootfs"]["diff_ids"]) > 0)
        # Local, non-release names keyed by config. An existing conflicting name is never replaced.
        tag = "foldreach-local/" + name + ":sha256-" + key(config_id)
        yield name, tag, config_id, layers, config["rootfs"]["diff_ids"]


def reader(directory, seen=None):
    require(stat.S_ISDIR(directory.lstat().st_mode))

    def read(digest):
        filename = key(digest)
        path = directory / filename
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 0 < info.st_size < 150 * 1024 * 1024)
        if seen is not None:
            seen.add(filename)
        return checked(path.read_bytes(), digest)
    return read


def check(directory=DATA):
    seen = set()
    read = reader(directory, seen)
    for arch in ARCHES:
        for _, _, _, layers, _ in runtime(arch, read):
            for digest in layers:
                read(digest)
    require(seen == {p.name for p in directory.iterdir()})


def stage(directory, saved):
    """Consume docker save output as data only. Do not extract paths, tags, or metadata from the engine."""
    require(not directory.exists())
    directory.mkdir()
    with tarfile.open(saved, "r:") as archive:
        def copy(digest):
            path = directory / key(digest)
            if path.exists():
                return checked(path.read_bytes(), digest)
            item = archive.getmember("blobs/sha256/" + key(digest))
            require(item.isfile() and 0 < item.size < 150 * 1024 * 1024)
            data = checked(archive.extractfile(item).read(), digest)
            path.write_bytes(data)
            return data
        for arch in ARCHES:
            for _, _, _, layers, _ in runtime(arch, copy):
                for digest in layers:
                    copy(digest)
    check(directory)


def local_docker(*command, **kwargs):
    return subprocess.check_output(["docker", *command], env={"HOME": str(Path.home()), "PATH": os.environ["PATH"]},
                                   timeout=180, text=True, **kwargs).strip()


def installed(docker, load=False, directory=DATA):
    require(docker("context", "inspect", "--format", "{{.Endpoints.docker.Host}}").startswith("unix://"))
    arch = docker("version", "--format", "{{.Server.Arch}}")
    read = reader(directory)
    results = {}
    for name, tag, config, layers, diff_ids in runtime(arch, read):
        if load and not docker("image", "ls", "--filter", "reference=" + tag, "-q"):
            with tempfile.TemporaryDirectory() as tmp:
                archive = Path(tmp) / "runtime.tar"
                with tarfile.open(archive, "w") as bundle:
                    def add(path, data):
                        entry = tarfile.TarInfo(path)
                        entry.size = len(data)
                        bundle.addfile(entry, io.BytesIO(data))
                    for digest in dict.fromkeys([config, *layers]):
                        add(key(digest), read(digest))
                    add("manifest.json", json.dumps([{"Config": key(config), "RepoTags": [tag],
                                                       "Layers": [key(d) for d in layers]}]).encode())
                docker("image", "load", "-i", str(archive))
        info = json.loads(docker("image", "inspect", tag))[0]
        require(info["Architecture"] == arch and info["Os"] == "linux" and info["RootFS"]["Layers"] == diff_ids)
        # Containerd image IDs can identify a manifest, unlike legacy graphdriver config IDs.
        # Export only this tag to check the true config digest before accepting the local alias.
        if info["Id"] != config:
            with tempfile.TemporaryDirectory() as tmp:
                saved = Path(tmp) / "local.tar"
                docker("image", "save", "-o", str(saved), tag)
                with tarfile.open(saved, "r:") as archive:
                    entries = json.load(archive.extractfile("manifest.json"))
                    require(len(entries) == 1)
                    checked(archive.extractfile(entries[0]["Config"]).read(), config)
        results[name] = tag
    return results


def main():
    parser = argparse.ArgumentParser(description="核验双架构运行镜像，或导入本机所需架构。不会联网、启动容器或改动已有镜像。")
    parser.add_argument("action", choices=["check", "load", "gateway"])
    args = parser.parse_args()
    if args.action == "gateway":
        print(installed(local_docker)["python"])
        return
    check()
    print("已校验 Python、coturn 的 Linux amd64 与 arm64 镜像清单和全部数据层。")
    if args.action == "load":
        installed(local_docker, load=True)
        print("已校验本机镜像。可设置 FOLDREACH_OFFLINE=1 后使用 ops.py。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, AttributeError, TypeError, IndexError, tarfile.TarError, subprocess.SubprocessError):
        sys.exit("镜像校验未通过。请核对完整自部署包、本机 Docker、架构及已有镜像。")
