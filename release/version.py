#!/usr/bin/env python3
"""Check product versions, or deliberately bump all of them together."""
import argparse
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
VERSION_FILE = "release/version.json"
SEMVER = r"(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}"
# Keep edits specific to product fields. Leave package dependencies, history and protocol versions alone.
FIELDS = {
    "desktop/src/package.json": [(r'"version"\s*:\s*"', "version", 1), (r'"build"\s*:\s*', "build", 1)],
    "web/package.json": [(r'"version"\s*:\s*"', "version", 1)],
    "harmonyos/oh-package.json5": [(r'"version"\s*:\s*"', "version", 1)],
    "harmonyos/AppScope/app.json5": [
        (r'"versionName"\s*:\s*"', "version", 1), (r'"versionCode"\s*:\s*', "build", 1)],
    "android/app/build.gradle": [(r"versionName\s+'", "version", 1), (r"versionCode\s+", "build", 1)],
    "Foldreach.xcodeproj/project.pbxproj": [
        (r"MARKETING_VERSION\s*=\s*", "version", 2), (r"CURRENT_PROJECT_VERSION\s*=\s*", "build", 2)],
}
# These files may instead derive the value at runtime. Only rewrite product labels/paths still present.
LABELS = [
    "desktop/USAGE.txt", "desktop/tests/windows-pair.cjs", "scripts/build-android.sh",
    "scripts/build-harmonyos.sh", "scripts/build-wechat.mjs", "web/src/main.tsx",
    "web/src/ui/home.tsx", "web/src/ui/settings.tsx", "web/tests/harmony-shell.mjs", "web/tests/android-preview.mjs",
    "release/selfhost.md",
]
LABEL = r"(?:Foldreach[- ]|versionName=|(?:Windows|Linux|\{platform\}) · )"


def validate(version, build):
    if not isinstance(version, str) or not re.fullmatch(SEMVER, version):
        raise ValueError("Expected MAJOR.MINOR.PATCH with no leading zeroes")
    numbers = tuple(map(int, version.split(".")))
    if any(n > limit for n, limit in zip(numbers, (255, 255, 65535))):
        raise ValueError("Version exceeds Windows Installer limits")
    if type(build) is not int or not 1 <= build <= 2100000000:
        raise ValueError("Invalid platform build number")
    return numbers


def load(root=ROOT):
    value = json.loads((root / VERSION_FILE).read_text())
    validate(value["version"], value["build"])
    return value


def changes(root, current, target):
    """Validate the complete edit set before writing the first file."""
    result = {}
    for name in [*FIELDS, *LABELS]:
        path = root / name
        original = text = path.read_text()
        fields = FIELDS.get(name, [(LABEL, "version", None)])
        for prefix, field, count in fields:
            value = SEMVER if field == "version" else r"[0-9]+"
            pattern = re.compile(f"({prefix})({value})(?![0-9.])")
            matches = pattern.findall(text)
            if (count is not None and len(matches) != count) or any(
                    found != str(current[field]) for _, found in matches):
                raise ValueError(f"Unexpected {field} in {name}, expected {current[field]}")
            text = pattern.sub(lambda match: match[1] + str(target[field]), text)
        if original != text:
            result[path] = text
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--print", choices=["version", "build"], dest="field")
    group.add_argument("--set", nargs=2, metavar=("VERSION", "BUILD"))
    args = parser.parse_args()
    current = load()
    if args.field:
        print(current[args.field])
        return
    target = current
    if args.set:
        target = {"version": args.set[0], "build": int(args.set[1])}
        if (validate(**target) <= validate(**current) or target["build"] <= current["build"]):
            parser.error("Both version and build must increase")
    edits = changes(ROOT, current, target)
    if args.set:
        edits[ROOT / VERSION_FILE] = json.dumps(target, indent=4) + "\n"
        for path, content in edits.items():
            path.write_text(content)
        changes(ROOT, target, target)
    print(f"PASS Foldreach {target['version']} ({target['build']})")


if __name__ == "__main__":
    main()
