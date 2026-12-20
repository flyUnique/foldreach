#!/usr/bin/env python3
"""只读检查发布与自部署材料的声明。只输出固定字段，不读取密钥内容，不调用系统工具。"""
import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import stat
import sys
from urllib.parse import urlsplit

# Each entry names a configuration input, never a password or token value.
TARGETS = {
    "windows": ("Windows · Authenticode", [
        ("WINDOWS_PFX", "file", "签名证书及密钥库"),
        ("WINDOWS_CERT_SHA256", "pin", "签名证书指纹"),
        ("RFC3161_HTTPS", "timestamp", "时间戳服务")],
        "需人工确认受信证书链、密钥使用权限和时间戳服务。"),
    "macos": ("Mac · Developer ID 与公证", [
        ("MAC_SIGN_IDENTITY", "identity", "完整 Developer ID Application 身份"),
        ("MAC_NOTARY_PROFILE", "text", "公证凭据配置名")],
        "需人工确认应用与框架同团队、签名私钥及公证凭据可用。"),
    "ios": ("iOS · IPA 与 TestFlight", [
        ("APPLE_TEAM_ID", "team", "Apple 开发团队 ID")],
        "需人工确认 app.foldreach.ios 的签名身份、描述文件及 App Store Connect 权限。"),
    "apt": ("Linux · APT", [
        ("APT_SIGNING_HOME", "directory", "GPG 专用密钥目录"),
        ("APT_PRIMARY_FINGERPRINT", "fingerprint", "归档主密钥完整指纹")],
        "需人工确认 GPG 签名代理、可信公钥分发和仓库 HTTPS 地址。"),
    "android": ("Android · APK 与 AAB", [
        ("ANDROID_KEYSTORE", "file", "签名密钥库"),
        ("ANDROID_ALIAS", "alias", "密钥别名"),
        ("ANDROID_CERT_SHA256", "pin", "签名证书指纹")],
        "需人工确认上传证书与应用商店记录一致。"),
    "harmonyos": ("鸿蒙 · HAP 与 APP", [
        ("HARMONY_P12", "p12", "密钥库及同目录的同名 .cer 和 .p7b"),
        ("HARMONY_ALIAS", "alias", "密钥别名"),
        ("HARMONY_CERT_SHA256", "pin", "发布证书指纹")],
        "需人工确认 org.foldreach.controller 的应用市场发布 Profile 及有效期。"),
    "wechat": ("微信 · 小程序开发版", [
        ("WECHAT_APP_ID", "appid", "小程序 AppID"),
        ("WECHAT_ORIGIN", "wechat", "HTTPS 业务域名"),
        ("FOLDREACH_WECHAT_PRIVATE_KEY", "file", "上传密钥文件")],
        "需人工确认业务域名已校验、上传权限及 miniprogram-ci 依赖。"),
    "updates": ("桌面 · 受信更新源", [
        ("FOLDREACH_UPDATE_CONFIG", "config", "打包用公开配置"),
        ("UPDATE_PUBLIC_PEM", "file", "Ed25519 公钥文件"),
        ("UPDATE_PRIVATE_PEM", "file", "离线签名机上的 Ed25519 私钥文件")],
        "需人工确认客户端固定的公钥、私钥对应关系、HTTPS 站点及清单更新时间。"),
    "delivery": ("离线交付 · ZIP 分离签名", [
        ("DELIVERY_SIGNING_KEY", "secret", "独立的 OpenSSH Ed25519 签名私钥"),
        ("DELIVERY_PUBLIC_KEY", "file", "单个 OpenSSH Ed25519 公钥"),
        ("DELIVERY_KEY_FINGERPRINT", "ssh-pin", "通过独立可信渠道取得的 SHA256 公钥指纹")],
        "仅签名机需要私钥。接收方只需独立可信的公钥指纹、公钥、ZIP 和相邻的 .sig 文件。"),
    "center": ("自部署 · 协调中心", [
        ("FOLDREACH_CENTER_HOME", "center", "中心配置、私有密钥、TLS 和状态目录")],
        "需 config.json、keys/{host-token,turn-secret,admin-token,metrics-token}、tls/{fullchain.pem,privkey.pem} 及 state/。核对域名、TURN 地址、管理端隔离与备份。"),
    "turn": ("自部署 · TURN 节点", [
        ("FOLDREACH_TURN_HOME", "turn", "节点配置和密钥目录")],
        "每节点需 config.json 和 keys/turn-secret。核对共享密钥分发、公网地址、端口和防火墙。"),
    "gateway": ("自部署 · 网页网关", [
        ("GATEWAY_ORIGIN", "origin", "同源 HTTPS 入口"),
        ("GATEWAY_MESH", "domain", "协调域名，未设置时沿用 TURN_HOST")],
        "需人工确认 HTTPS 证书、反向代理、WebSocket 和允许连接的目标。"),
}
PATTERNS = {
    "pin": r"[0-9a-fA-F]{64}",
    "ssh-pin": r"SHA256:[A-Za-z0-9+/]{43}",
    "fingerprint": r"(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})",
    "team": r"[A-Z0-9]{10}",
    "appid": r"wx[0-9a-f]{16}",
    "identity": r"Developer ID Application: .+ \([A-Z0-9]{10}\)",
    "alias": r"[a-zA-Z0-9][a-zA-Z0-9._-]*",
    "text": r".+",
    "timestamp": r"https://[a-zA-Z0-9.-]+(?:/[^?# ]*)?",
}
LABELS = {"configured": "已配置", "missing": "缺少", "invalid": "待修正"}
CENTRAL = {
    "center": ["state/", "keys/admin-token", "keys/metrics-token", "keys/host-token",
               "tls/", "tls/fullchain.pem", "tls/privkey.pem"],
    "turn": []
}


def domain(value):
    return len(value) <= 253 and re.fullmatch(
        r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", value)


def valid(kind, value):
    if value != value.strip() or len(value) > 4096 or any(not char.isprintable() for char in value):
        return False
    if kind in PATTERNS:
        return re.fullmatch(PATTERNS[kind], value)
    if kind == "domain":
        return domain(value)
    if kind in ("wechat", "origin"):
        url = urlsplit(value)
        host = url.hostname or ""
        suffix = f":{url.port}" if url.port and kind == "origin" else ""
        return domain(host) and value == "https://" + host + suffix
    # Paths are declarations only by default. In particular, do not probe mounted shares or cloud files.
    file = Path(value)
    return (file.is_absolute() and not value.startswith(("//", "\\\\")) and ".." not in file.parts
            and (kind != "p12" or file.suffix == ".p12")
            and (kind != "ca" or file.suffix.lower() in (".pem", ".crt"))
            and (kind != "config" or file != Path(__file__).absolute().with_name("update-config.json")))


def metadata(path, directory=False, private=False, public_ca=False):
    # lstat only. Never open a key, read a directory listing or resolve links into a second location.
    try:
        info = path.lstat()
        if directory:
            if not stat.S_ISDIR(info.st_mode):
                return "invalid"
        elif not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
            return "invalid"
        # The gateway reads this public trust bundle as an unprivileged user in a read-only container.
        if public_ca and os.name == "posix" and (info.st_mode & 0o022 or not info.st_mode & 0o004):
            return "invalid"
        if private and os.name == "posix" and (info.st_uid != os.geteuid()
                or stat.S_IMODE(info.st_mode) != (0o700 if directory else 0o600)
                or not directory and info.st_nlink != 1):
            return "invalid"
        return "configured"
    except FileNotFoundError:
        return "missing"
    except (ValueError, OSError):
        return "invalid"


def inspect(variable, kind, label, env, files):
    value = env.get(variable)
    if not value and variable == "GATEWAY_MESH":
        value = env.get("TURN_HOST")
    status = "missing"
    extra = []
    if value:
        try:
            status = "configured" if valid(kind, value) else "invalid"
        except ValueError:
            status = "invalid"
    if status == "configured" and files and kind in {"directory", "file", "config", "p12", "secret", "ca", *CENTRAL}:
        path = Path(value)
        status = metadata(path, kind in {"directory", *CENTRAL}, kind in CENTRAL or kind == "secret",
                          public_ca=kind == "ca")
        if status == "configured" and kind == "p12":
            for extension in (".cer", ".p7b"):
                extra.append(("同名 " + extension, metadata(path.with_suffix(extension))))
        if status == "configured" and kind in CENTRAL:
            blocked = set()
            for name in ["config.json", "keys/", "keys/turn-secret", *CENTRAL[kind]]:
                if any(name.startswith(prefix) for prefix in blocked):
                    continue
                item = metadata(path / name, name.endswith("/"), name != "tls/fullchain.pem")
                if item != "configured" and name.endswith("/"):
                    blocked.add(name)
                extra.append((name, item))
    return [{"variable": variable, "label": name, "status": state} for name, state in [(label, status), *extra]]


def report(targets, env, files):
    sections = []
    summary = Counter({key: 0 for key in LABELS})
    for target in targets:
        title, fields, manual = TARGETS[target]
        checks = [record for field in fields for record in inspect(*field, env, files)]
        if target == "gateway" and "GATEWAY_CA_FILE" in env:
            checks.extend(inspect("GATEWAY_CA_FILE", "ca", "协调服务的公开 CA 证书文件", env, files))
        summary.update(record["status"] for record in checks)
        sections.append({"id": target, "title": title, "checks": checks, "manual": manual})
    return {"schema": 1, "mode": "metadata" if files else "declarations", "summary": summary, "targets": sections}


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Argparse normally repeats user input in an error. The CLI accepts no values containing credentials.
        self.exit(2, "参数不正确。使用 --help 查看可选目标，请勿将凭据作为参数传递。\n")


def main():
    parser = Parser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--target", action="append", choices=TARGETS, help="可重复指定，默认显示全部")
    parser.add_argument("--files", action="store_true", help="仅限本机路径，附加检查文件类型、非空和部署目录权限")
    parser.add_argument("--strict", action="store_true", help="所选目标存在缺失或待修正项时返回 1")
    parser.add_argument("--json", action="store_true", help="输出适合 CI 使用的 JSON")
    args = parser.parse_args()
    result = report(dict.fromkeys(args.target or TARGETS), os.environ, args.files)
    counts = result["summary"]
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        print("只读预检 · " + ("声明及本机文件元数据" if args.files else "仅核对配置声明与格式"))
        for section in result["targets"]:
            print("\n" + section["title"])
            for check in section["checks"]:
                print(f"  [{LABELS[check['status']]}] {check['variable']} · {check['label']}")
            print("  " + section["manual"])
        print("\n" + " · ".join(f"{LABELS[state]} {counts[state]}" for state in LABELS))
        print("未读取密钥内容，未验证签名、账户权限、网络或可部署性。")
    if args.strict and (counts["missing"] or counts["invalid"]):
        sys.exit(1)


if __name__ == "__main__":
    main()
