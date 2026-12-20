#!/usr/bin/env python3
"""Publish neither keys nor packages. Create a fresh, signed APT snapshot from two verified .debs."""
import argparse
from datetime import datetime, timedelta, timezone
from email.utils import format_datetime
import gzip
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from version import load

ARCHES = ["amd64", "arm64"]


def output(args, root):
    return subprocess.check_output(args, cwd=root)


def index(root, packages, version):
    pool = Path("pool/main/f/foldreach")
    (root / pool).mkdir(parents=True)
    suite = root / "dists/stable"
    for arch in ARCHES:
        filename = f"foldreach_{version}_{arch}.deb"
        source = packages / filename
        if not source.is_file() or source.is_symlink():
            raise ValueError(f"Expected a regular file named {filename}")
        destination = root / pool / filename
        shutil.copyfile(source, destination)
        fields = output(["dpkg-deb", "--field", destination, "Package", "Architecture", "Version"], root)
        if set(fields.decode().splitlines()) != {"Package: foldreach", "Architecture: " + arch, "Version: " + version}:
            raise ValueError("Wrong deb identity or version")
        folder = suite / "main" / ("binary-" + arch)
        folder.mkdir(parents=True)
        packages_list = output(["dpkg-scanpackages", "--arch", arch, pool], root)
        if packages_list.count(b"Package: foldreach\n") != 1 or b"SHA256: " not in packages_list:
            raise ValueError("Missing package index or digest")
        (folder / "Packages").write_bytes(packages_list)
        (folder / "Packages.gz").write_bytes(gzip.compress(packages_list, mtime=0))
    now = datetime.now(timezone.utc)
    release = ["Origin: Foldreach", "Label: Foldreach", "Suite: stable", "Codename: stable",
               "Date: " + format_datetime(now, usegmt=True),
               "Valid-Until: " + format_datetime(now + timedelta(days=14), usegmt=True),
               "Architectures: " + " ".join(ARCHES), "Components: main", "SHA256:"]
    for item in sorted(suite.rglob("Packages*")):
        checksum = hashlib.sha256(item.read_bytes()).hexdigest()
        release.append(f" {checksum} {item.stat().st_size} {item.relative_to(suite)}")
    (suite / "Release").write_text("\n".join(release) + "\n")
    return suite


def sign(root, suite, fingerprint):
    if not re.fullmatch(r"[0-9A-F]{40}|[0-9A-F]{64}", fingerprint):
        raise ValueError("Use the complete primary GPG fingerprint")
    gpg = ["gpg", "--no-options", "--batch", "--no-tty"]
    keyring = root / "foldreach-archive-keyring.gpg"
    keyring.write_bytes(output([*gpg, "--export-options", "export-minimal", "--export", fingerprint], root))
    details = output([*gpg, "--with-colons", "--show-keys", keyring], root).decode().splitlines()
    ids = [line.split(":")[9] for line in details if line.startswith("fpr:")]
    if not ids or ids[0] != fingerprint or sum(line.startswith("pub:") for line in details) != 1:
        raise ValueError("Public archive key does not match the requested primary fingerprint")
    signing = [*gpg, "--local-user", fingerprint, "--digest-algo", "SHA256"]
    subprocess.run([*signing, "--output", "InRelease", "--clearsign", "Release"], cwd=suite, check=True)
    subprocess.run([*signing, "--output", "Release.gpg", "--armor", "--detach-sign", "Release"], cwd=suite, check=True)
    subprocess.run(["gpgv", "--keyring", keyring, "InRelease"], cwd=suite, check=True)
    subprocess.run(["gpgv", "--keyring", keyring, "Release.gpg", "Release"], cwd=suite, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path, help="directory containing amd64 and arm64 debs")
    parser.add_argument("output", type=Path, help="a new snapshot directory")
    parser.add_argument("--fingerprint", required=True, help="dedicated archive signing key fingerprint")
    args = parser.parse_args()
    if not os.environ.get("GNUPGHOME") or not Path(os.environ["GNUPGHOME"]).is_absolute():
        parser.error("Set GNUPGHOME to an absolute path to a dedicated, pre-provisioned keyring")
    if args.output.exists() or args.output.is_symlink():
        parser.error("Refusing to overwrite an existing APT repository")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(dir=args.output.parent.resolve(), prefix=".apt-"))
    try:
        version = load()["version"]
        suite = index(stage, args.packages, version)
        sign(stage, suite, args.fingerprint.upper())
        for item in stage.rglob("*"):
            item.chmod(0o755 if item.is_dir() else 0o644)
        stage.chmod(0o755)
        stage.rename(args.output)
        print("PASS signed Foldreach APT snapshot", version, "amd64 arm64")
    finally:
        if stage.exists():
            shutil.rmtree(stage)


if __name__ == "__main__":
    main()
