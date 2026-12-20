#!/usr/bin/env python3
"""Offline OpenSSH detached signature for a versioned Foldreach ZIP, independent of platform signing."""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IDENTITY = "foldreach-release"


def require(value):
    if not value:
        raise ValueError()


def regular(path, limit=None):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_size > 0 and (limit is None or info.st_size <= limit))
    return info


def ssh(*args, data=None, stream=None):
    # No agent lookup, SSH connection, askpass program or client configuration.
    env = {"PATH": os.environ["PATH"], "SSH_ASKPASS_REQUIRE": "never"}
    result = subprocess.run(["ssh-keygen", *args], stdin=stream, input=data, env=env,
                            check=True, capture_output=True)
    return result.stdout


def trusted(public, fingerprint):
    regular(public, 8192)
    lines = public.read_bytes().splitlines()
    require(len(lines) == 1 and re.fullmatch(r"SHA256:[A-Za-z0-9+/]{43}", fingerprint))
    fields = lines[0].split()
    require(len(fields) >= 2 and fields[0] == b"ssh-ed25519" and re.fullmatch(rb"[A-Za-z0-9+/]{68}", fields[1]))
    key = b" ".join(fields[:2]) + b"\n"
    observed = ssh("-l", "-E", "sha256", "-f", "-", data=key).decode("ascii").split()
    require(len(observed) >= 2 and observed[1] == fingerprint)
    return IDENTITY.encode() + b" " + key


def process(package, public, fingerprint, signing=None):
    version = json.loads((ROOT / "release/version.json").read_bytes())["version"]
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version))
    require(package.name in {f"Foldreach-{version}-{name}.zip" for name in ("selfhost", "source", "complete")})
    before = regular(package)
    signature = package.with_suffix(".zip.sig")
    namespace = package.name + "@foldreach.app"
    allowed = trusted(public, fingerprint)
    if signing:
        require(not signature.exists() and not signature.is_symlink())
        key_info = regular(signing, 65536)
        require(not signing.resolve().is_relative_to(ROOT) and key_info.st_nlink == 1)
        if os.name == "posix":
            require(key_info.st_uid == os.geteuid() and stat.S_IMODE(key_info.st_mode) in (0o400, 0o600))
    else:
        regular(signature, 8192)

    # Verify the newly signed message before publishing the signature, or use the existing signature read-only.
    with package.open("rb") as stream, tempfile.TemporaryDirectory(dir=package.parent if signing else None) as work:
        require(os.path.samestat(before, os.fstat(stream.fileno())))
        trust = Path(work) / "allowed_signers"
        trust.write_bytes(allowed)
        proof = Path(work) / "release.sig"
        if signing:
            data = ssh("-Y", "sign", "-f", signing, "-n", namespace, stream=stream)
            stream.seek(0)
        else:
            data = signature.read_bytes()
        require(re.fullmatch(rb"-----BEGIN SSH SIGNATURE-----\n[A-Za-z0-9+/=\n]+-----END SSH SIGNATURE-----\n?", data))
        proof.write_bytes(data)
        ssh("-Y", "verify", "-f", trust, "-I", IDENTITY, "-n", namespace, "-s", proof, stream=stream)
        after = regular(package)
        require(os.path.samestat(before, after) and before.st_size == after.st_size
                and before.st_mtime_ns == after.st_mtime_ns)
        if signing:
            os.link(proof, signature)  # One filesystem, fail if the final name has appeared.


def main():
    parser = argparse.ArgumentParser(description="对本地 ZIP 生成或核对 OpenSSH 分离签名，不联网，不覆盖已有签名。")
    parser.add_argument("action", choices=("sign", "verify"))
    parser.add_argument("package", type=Path)
    parser.add_argument("--public-key", type=Path, required=True)
    parser.add_argument("--fingerprint", required=True)
    parser.add_argument("--signing-key", type=Path)
    args = parser.parse_args()
    require((args.action == "sign") == bool(args.signing_key))
    process(args.package.absolute(), args.public_key.absolute(), args.fingerprint,
            args.signing_key.absolute() if args.signing_key else None)
    print("已签名并核对相邻的 .sig 文件。" if args.signing_key else "已核对公钥指纹、文件名与完整 ZIP 签名。")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, TypeError, subprocess.SubprocessError):
        sys.exit("签名或校验未通过。请核对构建版本、独立公钥指纹、密钥权限、签名文件及 OpenSSH。")
