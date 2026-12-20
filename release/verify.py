#!/usr/bin/env python3
"""Read-only verification for a clean source or server bundle. Only standard library dependencies."""
import hashlib
from pathlib import Path, PurePosixPath
import re
import stat
import sys

MANIFEST = "CONTENTS.sha256"


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def members(root):
    paths = {}
    for target in root.rglob("*"):
        mode = target.lstat().st_mode
        if stat.S_ISDIR(mode):
            continue
        if not stat.S_ISREG(mode):
            raise ValueError()
        name = target.relative_to(root).as_posix()
        if name != MANIFEST:
            paths[name] = target
    return paths


def manifest(root):
    return "".join(f"{digest(path)}  {name}\n" for name, path in sorted(members(root).items()))


def verify(root):
    record = root / MANIFEST
    if not stat.S_ISREG(record.lstat().st_mode) or record.stat().st_size > 1024 * 1024:
        raise ValueError()
    expected = {}
    for line in record.read_text(encoding="utf-8").splitlines():
        value, name = line.split("  ", 1)
        if (not re.fullmatch("[0-9a-f]{64}", value) or not name or name in expected or
                PurePosixPath(name).is_absolute() or ".." in PurePosixPath(name).parts or "\\" in name):
            raise ValueError()
        expected[name] = value
    actual = members(root)
    if not expected or expected.keys() != actual.keys():
        raise ValueError()
    if not all(digest(path) == expected[name] for name, path in actual.items()):
        raise ValueError()
    return len(actual)


if __name__ == "__main__":
    try:
        root = Path(__file__).resolve().parents[1]
        print(f"已核对 {verify(root)} 个文件，未启动任何服务。")
    except (OSError, ValueError):
        sys.exit("文件有缺失、修改或新增。请从可信来源重新解压到空目录后核对。")
