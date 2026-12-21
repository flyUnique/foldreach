#!/usr/bin/env python3
"""Create clean source and self-host ZIPs. Network, private credentials and live servers are never needed."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path[:0] = [str(ROOT / "Relay"), str(ROOT / "release")]
import bundle
import images
import verify


VERSION = json.loads((ROOT / "release/version.json").read_text())["version"]
BASE = "Foldreach-" + VERSION
TOP = {".gitignore", "README.md", "AGENTS.md", "LICENSE", "NOTICE", "Package.resolved", "Package.swift",
       "Apps", "Foldreach.xcodeproj", "Relay", "Sources", "Tests", "android", "desktop", "docs",
       "harmonyos", "native", "release", "scripts", "web", "wechat"}
# Only these public documents are needed directly inside the runtime bundle.
DOCS = (
    "README.md", "AGENTS.md", "LICENSE", "NOTICE", "Apps/WebRTC-LICENSE.txt", "Sources/ReachMobileLogin/Acknowledgments.txt",
    "release/preflight.py", "release/verify.py", "release/version.json", "release/delivery.py",
    "release/update-config.json", "release/update.cjs",
    "docs/acceptance.md", "docs/acceptance-cross-platform.md", "docs/acceptance-lock-screen.md",
    "docs/acceptance-unattended.md", "docs/acceptance-0.5.md", "docs/control-center.md",
    "docs/acceptance-0.5.1.md", "docs/performance-0.5.1.md",
    "docs/acceptance-0.5.2.md", "docs/performance-0.5.2.md",
    "docs/apple-improvements.md", "docs/architecture.md", "docs/cross-platform.md", "docs/release.md",
    "docs/readme/desktop.png", "docs/readme/phone.png",
)
GATEWAY = ["CLIENT-NOTICE.txt", "GO-LICENSE.txt", "WEBSOCKET-LICENSE.txt", "LICENSE", "NOTICE", "Foldreach-web.zip"] + [
    f"foldreach-gateway-{system}-{cpu}" + (".exe" if system == "windows" else "")
    for system in ("linux", "windows", "darwin") for cpu in ("amd64", "arm64")]
FORBIDDEN = {".key", ".pem", ".pfx", ".p12", ".jks", ".cer", ".p7b", ".p8", ".dmp", ".sqlite", ".db",
             ".sqlite3", ".mobileprovision", ".keystore", ".fr", ".frbk", ".ipa", ".provisionprofile", ".log",
             ".sig", ".pub", ".csr", ".mobileconfig", ".gpg", ".asc", ".crt", ".ovpn"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def public(path):
    posix = PurePosixPath(path)
    require(posix.parts and posix.parts[0] in TOP and posix.as_posix() == path and
            not any(p in ("..", ".git", "xcuserdata", ".gradle", "node_modules", "build", "oh_modules",
                          "local.properties", "project.private.config.json", "__pycache__", "tls", "keys",
                          "state", ".DS_Store") for p in posix.parts), "Unexpected source path")
    require(not any(c in path for c in "\\\n\r\0:") and posix.suffix.lower() not in FORBIDDEN and
            (not posix.name.startswith(".env") or path == "Relay/.env.example"), "Private path in source selection")
    full = ROOT / path
    info = full.lstat()
    require(stat.S_ISREG(info.st_mode) and full.resolve() == full and info.st_size <= 5 * 1024 * 1024,
            "Unexpected file type or size")
    data = full.read_bytes()
    require(re.search(rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\s*[a-zA-Z0-9+/]{20,}", data) is None and
            re.search(rb"[/\\]Users[/\\][a-zA-Z0-9_.-]+[/\\]", data) is None,
            "Remove private material before packaging " + path)
    if path == "release/update-config.json":
        require(json.loads(data) == {}, "Use the unconfigured public template for this distribution")
    if path == "wechat/project.config.json":
        require(json.loads(data)["appid"] == "touristappid", "Expected a sample AppID")
    if path == "wechat/miniprogram/sites.js":
        require(not re.search(b"https?://", data), "Expected a placeholder site list")
    return full


def source_paths(include_untracked):
    if (ROOT / ".git").exists():
        command = ["git", "ls-files", "--cached", "-z"]
        if include_untracked:
            command.extend(["--others", "--exclude-standard"])
        names = subprocess.check_output(command, cwd=ROOT).decode("utf-8").strip("\0").split("\0")
    else:
        # Rebuilding from an exported copy keeps the original file selection, without build directories.
        names = [line.split("  ", 1)[1] for line in (ROOT / verify.MANIFEST).read_text().splitlines()]
    selected = sorted(set(names))
    require(set(DOCS) <= set(selected) and "scripts/package-selfhost.py" in selected and
            all("Relay/" + f in selected for f in bundle.FILES), "Missing source files. Check the Git selection.")
    return selected


def copy(src, dst, execute=None):
    require(stat.S_ISREG(src.lstat().st_mode) and src.resolve() == src.absolute(), "Only regular files can be packaged")
    dst.parent.mkdir(parents=True, exist_ok=True)
    require(not dst.exists(), "Duplicate package path")
    shutil.copyfile(src, dst)
    if execute is None:
        execute = src.stat().st_mode & 0o111
    dst.chmod(0o755 if execute else 0o644)


def archive(directory, output):
    """Stable order, Unix permissions and timestamp. Do not archive extended attributes or file owners."""
    (directory / verify.MANIFEST).write_bytes(verify.manifest(directory).encode("utf-8"))
    count = verify.verify(directory)
    with zipfile.ZipFile(output, "x", allowZip64=True) as target:
        for name, src in sorted(verify.members(directory).items()) + [(verify.MANIFEST, directory / verify.MANIFEST)]:
            info = zipfile.ZipInfo(directory.name + "/" + name, date_time=(2026, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (stat.S_IFREG | (0o755 if src.stat().st_mode & 0o111 else 0o644)) << 16
            if not name.startswith("runtime/") and src.suffix not in (".zip", ".png"):
                info.compress_type = zipfile.ZIP_DEFLATED
            with src.open("rb") as stream, target.open(info, "w") as writer:
                shutil.copyfileobj(stream, writer, 1024 * 1024)
    print(f"PASS {output.name} · {count} files")


def main():
    parser = argparse.ArgumentParser(description="打包经过筛选的源码和自部署运行目录。默认使用本地 Docker 中的双架构镜像。")
    parser.add_argument("--from-save", type=Path, help="从指定的多架构 docker save 归档读取镜像，仍核对上游摘要")
    parser.add_argument("--include-untracked", action="store_true", help="仅供首次提交前已审核的工作区使用")
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    parser.add_argument("--replace", action="store_true", help="允许替换同版本的两个生成包和对应校验文件")
    args = parser.parse_args()
    output = args.output.absolute()
    output.mkdir(parents=True, exist_ok=True)
    sources = output / f"{BASE}-source.zip"
    servers = output / "self-host" / f"{BASE}-selfhost.zip"
    servers.parent.mkdir(parents=True, exist_ok=True)
    archives = (sources, servers)
    outputs = (*archives, *(path.with_suffix(".zip.sha256") for path in archives))

    def writable():
        for target in archives:
            signature = target.with_suffix(".zip.sig")
            require(not signature.is_symlink() and not signature.exists(), "Choose a new output for signed archives")
        for target in outputs:
            require(not target.is_symlink() and (not target.exists() or (args.replace and target.is_file())),
                    "Choose a fresh output or --replace")

    writable()
    with tempfile.TemporaryDirectory(dir=output) as work:
        stage = Path(work)
        template = stage / sources.stem
        deploy = stage / servers.stem
        for name in source_paths(args.include_untracked):
            copy(public(name), template / name)
        archive(template, stage / sources.name)
        bundle.stage(deploy / "Relay")
        for name in DOCS:
            copy(template / name, deploy / name)
        copy(template / "release/selfhost.md", deploy / "START-HERE.md")
        copy(stage / sources.name, deploy / sources.name)
        for name in GATEWAY:
            path = Path("dist/gateway") / name
            copy(ROOT / path, deploy / path, name.startswith("foldreach-gateway-"))
        wechat = Path("dist/wechat") / f"{BASE}-wechat.zip"
        copy(ROOT / wechat, deploy / wechat)
        saved = args.from_save
        if not saved:
            saved = stage / "runtime.tar"
            subprocess.run(["docker", "image", "save", "--output", saved, *images.IMAGES.values()], check=True)
        images.stage(deploy / "runtime", saved)
        bundle.verify(deploy / "Relay")
        archive(deploy, stage / servers.name)
        for path in archives:
            data = f"{verify.digest(stage / path.name)}  {path.name}\n".encode("ascii")
            (stage / (path.name + ".sha256")).write_bytes(data)
        writable()
        for target in outputs:
            os.replace(stage / target.name, target)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit("未完成打包。请检查源码选择、客户端产物和两种架构的镜像。\n" + str(exc))
