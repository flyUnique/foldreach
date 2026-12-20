#!/usr/bin/env python3
"""Stage only named public runtime files, or verify an unpacked Relay directory without starting it."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
import tempfile


ROOT = Path(__file__).resolve().parent
MANIFEST = "runtime.sha256"
FILES = (
    ".env.example", "README.md", "bundle.py", "ops.py", "images.py", "doctor.py", "admin.py", "center.py", "server.py",
    "compose.yaml", "compose.gateway.yaml", "turnserver.conf",
    "deploy/admin.nginx.conf", "deploy/gateway.nginx.conf", "deploy/center.example.json", "deploy/turn.example.json",
    "deploy/compose.center.yaml", "deploy/compose.turn.yaml", "deploy/compose.gateway-ca.yaml",
    "deploy/probe.py", "deploy/turn.sh",
    "panel/app.css", "panel/app.js", "panel/index.html", "panel/mark.svg", "qa/overview.png"
)
DIRECTORIES = {"deploy", "panel", "qa"}


def require(value):
    if not value:
        raise ValueError()


def read_public(root, name):
    """Only called with a constant path from FILES or MANIFEST, never a manifest-provided path."""
    path = root / name
    require(stat.S_ISDIR(path.parent.lstat().st_mode))
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 0 < info.st_size <= 2 * 1024 * 1024)
    with os.fdopen(os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)), "rb") as source:
        require(os.path.samestat(info, os.fstat(source.fileno())))
        value = source.read()
    if name == ".env.example":
        require([line for line in value.decode().splitlines() if not line.startswith("#")] == [
            "TURN_HOST=desk.example.org", "PUBLIC_IP=192.0.2.10", "HOST_TOKEN=", "TURN_SECRET=", "RELAY_ONLY=0"])
    if name.endswith(".example.json"):
        values = json.loads(value)
        require(values["NETWORK"] == "host")
        if name == "deploy/center.example.json":
            require(values["SIGNAL_DOMAIN"] == "desk.example.org" and not values["ADMIN_ORIGIN"]
                    and values["TURN_HOSTS"] == "east.example.org,west.example.org"
                    and values["BIND"] == "192.0.2.20")
            require(all(isinstance(value, int) or key in {
                "ROLE", "BIND", "SIGNAL_DOMAIN", "TURN_HOSTS", "DEFAULT_CAP", "ADMIN_ORIGIN", "NETWORK"
            } for key, value in values.items()))
            require(values["ROLE"] == "center" and values["DEFAULT_CAP"] in ("control", "view", "blocked"))
        else:
            require(values == {"ROLE": "turn", "TURN_HOST": "east.example.org", "NETWORK": "host",
                               "BIND": "192.0.2.21", "PUBLIC_IP": "192.0.2.21"})
    if name.endswith(".py"):
        compile(value, name, "exec")  # Syntax only. Do not import the deployed runtime.
    return value


def checksums(files):
    return "".join(hashlib.sha256(files[name]).hexdigest() + "  " + name + "\n"
                   for name in sorted(FILES)).encode("ascii")


def verify(root):
    expected = set(FILES) | DIRECTORIES | {MANIFEST}
    actual = {item.name for item in root.iterdir()}
    for name in DIRECTORIES:
        directory = root / name
        require(stat.S_ISDIR(directory.lstat().st_mode))
        actual.update(name + "/" + item.name for item in directory.iterdir())
    require(actual == expected)
    files = {name: read_public(root, name) for name in FILES}
    require(read_public(root, MANIFEST) == checksums(files))


def stage(destination):
    files = {name: read_public(ROOT, name) for name in FILES}
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists() or destination.is_symlink():
        require(stat.S_ISDIR(destination.lstat().st_mode) and not any(destination.iterdir()))
    with tempfile.TemporaryDirectory(dir=destination.parent) as work:
        output = Path(work) / "Relay"
        output.mkdir(mode=0o755)
        for name in DIRECTORIES:
            (output / name).mkdir(mode=0o755)
        for name, value in files.items():
            path = output / name
            path.write_bytes(value)
            path.chmod(0o755 if name in ("ops.py", "bundle.py") else 0o644)
        (output / MANIFEST).write_bytes(checksums(files))
        verify(output)
        output.rename(destination)


def main():
    parser = argparse.ArgumentParser(description="仅导出自部署所需的公开 Relay 文件，或只读核对解包后的文件。")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--output", type=Path, help="导出至新的或空的 Relay 目录")
    action.add_argument("--check", action="store_true", help="只读核对当前自部署包的文件清单和摘要")
    args = parser.parse_args()
    if args.check:
        verify(ROOT)
    else:
        stage(args.output.absolute())
    print(f"已核对 {len(FILES)} 个 Relay 运行文件。未启动服务或读取部署密钥。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, SyntaxError, TypeError):
        sys.exit("无法核对自部署材料。请检查公开模板、文件类型、目标目录和摘要。")
