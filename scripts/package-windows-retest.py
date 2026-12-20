#!/usr/bin/env python3
"""Export an offline retest kit for Windows QA without adding test code to the installed client."""
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile
import zipfile

from portable import portable_zip

ROOT = Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
MANIFEST = "desktop/src/package.json"
HASHES = "dist/SHA256SUMS"
TESTS = ["scripts/test-windows-package.ps1", "scripts/qa/windows-events.ps1",
         "scripts/qa/windows-video.cjs", "scripts/qa/windows-retest.md"]


def checksum(stream):
    value = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        value.update(block)
    return value.hexdigest()


def main():
    version = json.loads((ROOT / MANIFEST).read_bytes())["version"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Unexpected client version")
    base = f"Foldreach-{version}-windows-"
    name = base + "retest.zip"
    sums = name + ".sha256"
    if any((DIST / item).is_symlink() for item in (name, sums)) or (DIST / (name + ".sig")).exists():
        raise ValueError("Choose a new staging location for this kit")
    packages = ["windows/" + base + cpu + ".zip" for cpu in ("arm64", "x64")]
    with tempfile.TemporaryDirectory(dir=DIST) as directory:
        work = Path(directory)
        source = ROOT / HASHES
        if source.resolve() != source or not source.is_file():
            raise ValueError("Expected a regular checksum file")
        manifest = source.read_text(encoding="ascii").splitlines()
        portable_zip(ROOT, work / name, [MANIFEST, *TESTS, *("dist/" + p for p in packages)])
        # Keep the offline manifest verifiable without any of the other platforms.
        with zipfile.ZipFile(work / name, "a") as kit:
            subset = []
            for package in packages:
                with kit.open("dist/" + package) as stream:
                    expected = checksum(stream) + "  " + package
                if [line for line in manifest if line.endswith("  " + package)] != [expected]:
                    raise ValueError("Check Windows package against SHA256SUMS")
                subset.append(expected)
            entry = zipfile.ZipInfo(HASHES, (2026, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            kit.writestr(entry, ("\n".join(subset) + "\n").encode("ascii"))
        with (work / name).open("rb") as stream:
            (work / sums).write_text(checksum(stream) + "  " + name + "\n", encoding="ascii")
        for item in (name, sums):
            os.replace(work / item, DIST / item)
    print("PASS Windows QA package checksums and standalone scripts ·", name)


if __name__ == "__main__":
    main()
