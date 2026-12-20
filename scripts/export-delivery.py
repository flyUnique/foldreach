#!/usr/bin/env python3
"""Export a local, navigable archive using only explicit, already verified deliverables."""
import argparse
import hashlib
from html import escape
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
RELEASE = json.loads((ROOT / "release/version.json").read_bytes())
VERSION = RELEASE["version"]
BASE = "Foldreach-" + VERSION
TOP = BASE + "-complete"
SERVER = "self-host/" + BASE + "-selfhost.zip"
BUNDLE = TOP + ".zip"
CHECK = BUNDLE + ".sha256"
GUIDE = "START-HERE.md"
INDEX = "index.html"
HASHES = "SHA256SUMS"
CHUNK = 1024 ** 2

# Labels, notices and relative names define the complete allowlist. Scan neither dist nor hidden files.
DESKTOP = [
    ("macOS", "通用架构，使用本地临时签名。Mac 锁屏连接另需授权系统屏幕共享。",
     [("磁盘映像", f"macos/{BASE}-macOS-local.dmg"), ("应用 ZIP", f"macos/{BASE}-macOS-local.zip")]),
    ("Windows", "未正式签名。MSI 需要管理员批准，便携版完整解压后运行 Foldreach.exe。",
     [(arch.upper() + " " + ext.upper(), f"windows/{BASE}-windows-{arch}.{ext}")
      for ext in ("msi", "zip") for arch in ("x64", "arm64")]),
    ("Ubuntu / Linux", "推荐安装 deb。X11 可控制与共享，Wayland 共享需逐次选择屏幕，仅供查看。",
     [("x64 deb", f"linux/foldreach_{VERSION}_amd64.deb"), ("ARM64 deb", f"linux/foldreach_{VERSION}_arm64.deb"),
      ("x64 便携", f"linux/{BASE}-linux-x64.tar.gz"), ("ARM64 便携", f"linux/{BASE}-linux-arm64.tar.gz")]),
]
MOBILE = [
    ("iPhone / iPad", "未签名的设备归档。使用 Xcode 配置团队和设备后再签名安装。",
     [("XCArchive", f"ios/{BASE}-iOS-unsigned.xcarchive.zip")]),
    ("Android", "预览 APK 使用测试证书，仅供验证。其余两项供签名环境使用。",
     [("预览 APK", f"android/{BASE}-preview.apk"), ("未签名 APK", f"android/release/{BASE}-android-unsigned.apk"),
      ("未签名 AAB", f"android/release/{BASE}-android-unsigned.aab")]),
    ("HarmonyOS", "均未签名。使用 DevEco Studio 与自己的证书、Profile 完成安装或归档。",
     [("未签名 HAP", f"harmonyos/release/{BASE}-harmonyos-unsigned.hap"),
      ("未签名 APP", f"harmonyos/release/{BASE}-harmonyos-unsigned.app")]),
    ("微信小程序", "在开发者工具中导入。使用自己的 AppID 与已校验的 HTTPS 业务域名。",
     [("导入工程", f"wechat/{BASE}-wechat.zip")]),
]
GATEWAYS = [
    ("浏览器", "静态资源随网关内嵌。独立部署还需要同源 WebSocket 信令。", [("网页资源", "gateway/Foldreach-web.zip")]),
    ("独立网关", "按运行网关的主机选择。只允许连接配置过的目标，另请保留许可文件。",
     [(label + " " + arch, "gateway/foldreach-gateway-" + system + "-" + cpu + (".exe" if system == "windows" else ""))
      for label, system in (("Linux", "linux"), ("macOS", "darwin"), ("Windows", "windows"))
      for arch, cpu in (("x64", "amd64"), ("ARM64", "arm64"))]),
    ("组件许可", "再次分发时保留适用的第三方声明。",
     [("网页客户端", "gateway/CLIENT-NOTICE.txt"), ("Go", "gateway/GO-LICENSE.txt"),
      ("WebSocket", "gateway/WEBSOCKET-LICENSE.txt")]),
]
SOURCES = [
    ("工程源码", "含客户端、服务、测试、构建脚本、签名流程和验收记录。", [("源码 ZIP", BASE + "-source.zip")]),
    ("兼容路径", "供现有构建脚本引用的副本。日常安装优先选择上方对应平台的包。",
     [("Mac ZIP", "Foldreach-macOS.zip"), ("Android APK", f"android/{BASE}-unsigned.apk"),
      ("鸿蒙 HAP", f"harmonyos/{BASE}-unsigned.hap")]),
]
SECTIONS = (("desktop", "电脑", DESKTOP), ("mobile", "移动控制端", MOBILE), ("gateway", "网页与网关", GATEWAYS))


def require(value, message):
    if not value:
        raise ValueError(message)


def digest(stream, destination=None):
    value = hashlib.sha256()
    for chunk in iter(lambda: stream.read(CHUNK), b""):
        value.update(chunk)
        if destination:
            destination.write(chunk)
    return value.hexdigest()


def sha(path):
    require(path.resolve() == path and stat.S_ISREG(path.lstat().st_mode), "Invalid file " + path.name)
    with path.open("rb") as stream:
        return digest(stream)


def catalog():
    names = [SERVER] + [name for _, _, links in DESKTOP + MOBILE + GATEWAYS + SOURCES for _, name in links]
    require(len(names) == len(set(names)), "Duplicate delivery name")
    lines = (DIST / HASHES).read_bytes().decode().splitlines()
    result = {}
    for line in lines:
        token, name = line.split("  ", 1)
        require(re.fullmatch("[a-f0-9]{64}", token) and name in names and name not in result, "Unexpected file in SHA256SUMS")
        require(sha(DIST / name) == token, "Digest differs for " + name)
        result[name] = token
    require(set(result) == set(names), "Missing deliverables. Run verify-cross.py --delivery --write-checksums")
    result[HASHES] = sha(DIST / HASHES)
    return result


def size(name):
    value = (DIST / name).stat().st_size
    return f"{value / CHUNK:.1f} MiB" if value >= CHUNK else f"{max(1, round(value / 1024))} KiB"


def rows(items):
    result = []
    for title, description, links in items:
        buttons = "".join(f'<a download href="{escape(name)}" aria-label="{escape(title)} {escape(label)}">'
                          f'{escape(label)}<small>{size(name)}</small></a>' for label, name in links)
        result.append(f'<article><div><h3>{escape(title)}</h3><p>{escape(description)}</p></div>'
                      f'<div class="pair">{buttons}</div></article>')
    return "\n".join(result)


def render(number):
    html = (ROOT / "release/delivery.html").read_text(encoding="utf-8")
    sections = [f'<section id="{key}"><h2><span>0{i}</span> {title}</h2><div class="sheet">{rows(items)}</div></section>'
                for i, (key, title, items) in enumerate(SECTIONS, 1)]
    mark = (ROOT / "Relay/panel/mark.svg").read_text().replace("<svg ", '<svg aria-hidden="true" ')
    for tag, text in {"VERSION": VERSION, "BUILD": RELEASE["build"], "SERVER": SERVER, "SIZE": size(SERVER), "MARK": mark,
                      "COUNT": number, "SECTIONS": "\n".join(sections), "SOURCE": rows(SOURCES)}.items():
        html = html.replace("@@" + tag + "@@", str(text))
    require("@@" not in html, "Unpopulated page")
    return html.encode("utf-8")


def pack(base, checks, extra):
    with zipfile.ZipFile(base / BUNDLE, "x", allowZip64=True) as archive:
        for name, token in sorted(checks.items()):
            path = (base if name in extra else DIST) / name
            executable = name.startswith("gateway/foldreach-gateway-") and not name.endswith(".exe")
            info = zipfile.ZipInfo(TOP + "/" + name, (2026, 1, 1, 0, 0, 0))
            info.create_system = 3
            info.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
            info.file_size = path.stat().st_size
            if executable or path.suffix in (".txt", ".html", ".md", ".exe"):
                info.compress_type = zipfile.ZIP_DEFLATED
            with path.open("rb") as source, archive.open(info, "w") as writer:
                require(digest(source, writer) == token, "Content changed while building " + name)
    (base / CHECK).write_bytes(f"{sha(base / BUNDLE)}  {BUNDLE}\n".encode())


def verify(base, checks):
    require((base / CHECK).read_bytes() == f"{sha(base / BUNDLE)}  {BUNDLE}\n".encode(), "Delivery ZIP checksum mismatch")
    with zipfile.ZipFile(base / BUNDLE) as archive:
        require(sorted(archive.namelist()) == sorted(TOP + "/" + name for name in checks), "ZIP manifest mismatch")
        for name, expected in checks.items():
            with archive.open(TOP + "/" + name) as stream:
                require(digest(stream) == expected, "Unexpected content " + name)
    print("PASS", BUNDLE, "·", len(checks), "verified files ·", round((base / BUNDLE).stat().st_size / CHUNK), "MiB")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--check", action="store_true", help="Read-only comparison of the complete archive and the staging files")
    action.add_argument("--replace", action="store_true", help="Replace the four generated delivery files")
    args = parser.parse_args()
    checks = catalog()
    extra = {INDEX: render(len(checks) - 1), GUIDE: (ROOT / "release/selfhost.md").read_bytes()}
    checks.update({name: hashlib.sha256(content).hexdigest() for name, content in extra.items()})
    if args.check:
        for name in extra:
            require(sha(DIST / name) == checks[name], "Outdated guide " + name)
        verify(DIST, checks)
        return
    signature = DIST / (BUNDLE + ".sig")
    require(not signature.is_symlink() and not signature.exists(), "Use a new staging directory for signed releases")
    outputs = [*extra, BUNDLE, CHECK]
    for name in outputs:
        item = DIST / name
        require(not item.is_symlink() and (not item.exists() or (args.replace and item.is_file())),
                "Choose --replace to update " + item.name)
    with tempfile.TemporaryDirectory(dir=DIST) as folder:
        work = Path(folder)
        for name, content in extra.items():
            (work / name).write_bytes(content)
        pack(work, checks, extra)
        verify(work, checks)
        require(not signature.is_symlink() and not signature.exists(), "Signature was created during export")
        for name in outputs:
            os.replace(work / name, DIST / name)


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, zipfile.BadZipFile) as exc:
        sys.exit("无法核对完整本地交付包。\n" + str(exc))
