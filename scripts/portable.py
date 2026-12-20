#!/usr/bin/env python3
"""Build stable client ZIPs without retaining timestamps, file owners or previous archive entries."""
import argparse
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import tempfile
import zipfile


EPOCH = 1767225600  # 2026-01-01 UTC


def portable_zip(root, destination, names):
    root = root.resolve()
    selected = {}
    seen = set()
    for name in names:
        relative = PurePosixPath(name)
        if (not relative.parts or relative.is_absolute() or ".." in relative.parts or relative.as_posix() != name
                or any(char in name for char in "\\:\r\n\0") or name.casefold() in seen):
            raise ValueError("Invalid ZIP path")
        source = root / relative
        if source.resolve() != source or not stat.S_ISREG(source.lstat().st_mode) or source == destination.resolve():
            raise ValueError("Expected a regular input file")
        selected[name] = source
        seen.add(name.casefold())
    if not selected or destination.is_symlink():
        raise ValueError("No files or unsafe destination")
    destination.parent.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as work:
        output = Path(work) / "output.zip"
        with zipfile.ZipFile(output, "x") as archive:
            for name, source in sorted(selected.items()):
                info = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | (0o755 if source.suffix.lower() == ".exe" else 0o644)) << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                info.file_size = source.stat().st_size
                with source.open("rb") as reader, archive.open(info, "w") as writer:
                    shutil.copyfileobj(reader, writer, 1024 * 1024)
        os.replace(output, destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("files", nargs="+")
    args = parser.parse_args()
    portable_zip(args.root, args.output, args.files)
