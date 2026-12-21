#!/usr/bin/env python3
"""Turn a trusted Windows ZIP into a machine-wide, self-contained Windows Installer package."""
import argparse
import getpass
import hashlib
import json
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid
import xml.etree.ElementTree as xml
import zipfile

from version import load

# The family is constant across versions and CPUs so the two variants cannot collide in Program Files.
FAMILY = uuid.UUID("29ee9a26-7959-4856-a75b-ecb6d66b8e7f")
MACHINES = {"x64": 0x8664, "arm64": 0xAA64}


def guid(name):
    return str(uuid.uuid5(FAMILY, name)).upper()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(file):
    value = hashlib.sha256()
    with file.open("rb") as reader:
        for block in iter(lambda: reader.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def unpack(source, work, version, arch):
    require(source.is_file() and not source.is_symlink(), "Expected a regular ZIP file")
    seen = set()
    with zipfile.ZipFile(source) as package:
        require(len(package.infolist()) <= 2048 and sum(entry.file_size for entry in package.infolist()) <= 1 << 30,
                "ZIP too large")
        for entry in package.infolist():
            name = entry.filename.rstrip("/")
            require(name.split("/")[0] == "Foldreach" and name.lower() not in seen and
                    all(re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", part)
                        and not re.fullmatch(r"con|prn|aux|nul|com[1-9]|lpt[1-9]", part.split(".")[0], re.I)
                        and not part.endswith(".") for part in name.split("/"))
                    and Path(name).suffix.lower() not in {".p12", ".pfx", ".key", ".pem", ".jks", ".fr", ".dmp"}
                    and not stat.S_ISLNK(entry.external_attr >> 16), "Unsafe ZIP member")
            seen.add(name.lower())
            package.extract(entry, work)
    root = work / "Foldreach"
    app = root / "resources/app"
    meta = json.loads((app / "package.json").read_text())
    require(meta["name"] == "foldreach" and meta["version"] == version and meta["main"] == "main.cjs"
            and meta.get("build") == load()["build"], "Wrong application, version or build")
    for relative in ["Foldreach.exe", "resources/app/native/foldreach-input.exe"]:
        with (root / relative).open("rb") as stream:
            header = stream.read(4096)
        offset = struct.unpack_from("<I", header, 60)[0]
        require(header[:2] == b"MZ" and header[offset:offset+4] == b"PE\0\0" and
                struct.unpack_from("<H", header, offset+4)[0] == MACHINES[arch], "Wrong PE architecture")
    for relative in ["LICENSE", "NOTICE", "ELECTRON-LICENSE.txt", "LICENSES.chromium.html", "NATIVE-NOTICE.txt", "resources/app/main.cjs",
                     "resources/app/client/app.js", "resources/app/client/NOTICE.txt"]:
        require((root / relative).stat().st_size > 0, f"Missing {relative}")
    png = (app / "client/icon.png").read_bytes()
    require(png.startswith(b"\x89PNG\r\n\x1a\n") and struct.unpack_from(">II", png, 16) == (256, 256),
            "Expected a 256x256 app icon")
    (work / "Foldreach.ico").write_bytes(struct.pack("<HHHBBBBHHII", 0, 1, 1, 0, 0, 0, 0, 1, 32, len(png), 22) + png)
    return root


def installer(root, version, arch):
    wix = xml.Element("Wix", xmlns="http://schemas.microsoft.com/wix/2006/wi")
    add = xml.SubElement
    product = add(wix, "Product", Id=guid(f"{version}/{arch}"), UpgradeCode=str(FAMILY).upper(),
                  Name="Foldreach", Manufacturer="Foldreach", Version=version, Language="1033")
    add(product, "Package", InstallerVersion="500", Compressed="yes", InstallScope="perMachine")
    add(product, "Media", Id="1", Cabinet="app.cab", EmbedCab="yes")
    add(product, "MajorUpgrade", DowngradeErrorMessage="This or a later version of Foldreach is installed.")
    add(product, "Icon", Id="Foldreach.ico", SourceFile="Foldreach.ico")
    add(product, "Property", Id="ARPPRODUCTICON", Value="Foldreach.ico")
    target = add(product, "Directory", Id="TARGETDIR", Name="SourceDir")
    add(target, "Directory", Id="ProgramMenuFolder")
    programs = add(target, "Directory", Id="ProgramFiles64Folder")
    folders = {root: add(programs, "Directory", Id="INSTALLFOLDER", Name="Foldreach")}
    feature = add(product, "Feature", Id="Main", Title="Foldreach", Level="1")
    for file in sorted(root.rglob("*")):
        path = file.relative_to(root).as_posix()
        code = guid(f"{arch}/{path.lower()}")
        suffix = code.replace("-", "")
        if file.is_dir():
            folders[file] = add(folders[file.parent], "Directory", Id="D" + suffix, Name=file.name)
            continue
        component = add(folders[file.parent], "Component", Id="C" + suffix, Guid=code, Win64="yes")
        item = add(component, "File", Id="F" + suffix, Name=file.name, Source=f"Foldreach/{path}", KeyPath="yes")
        if path == "Foldreach.exe":
            add(item, "Shortcut", Id="StartMenu", Name="Foldreach", Advertise="yes", Icon="Foldreach.ico",
                Directory="ProgramMenuFolder", WorkingDirectory="INSTALLFOLDER")
        add(feature, "ComponentRef", Id="C" + suffix)
    work = root.parent
    xml.ElementTree(wix).write(work / "app.wxs", encoding="utf-8", xml_declaration=True)
    output = work / "Foldreach.msi"
    # wixl 0.106 supports the 64-bit component layout but has no ARM64 switch.
    # ARM64 uses that same layout, its own verified PE payload and an Arm64;1033 template.
    subprocess.run(["wixl", "-a", "x64", "-o", output, "app.wxs"], cwd=work, check=True)
    if arch == "arm64":
        subprocess.run(["msibuild", output, "-s", "Foldreach", "Foldreach", "Arm64;1033"], check=True)
    # Remove the previous version *inside* the rollback transaction, before any new files are written.
    subprocess.run(["msibuild", output, "-q", "UPDATE InstallExecuteSequence SET Sequence = 1501 "
                    "WHERE Action = 'RemoveExistingProducts'"], check=True)
    # A different ProductCode at the same version (other CPU) must not overwrite the same directory.
    upgrade = subprocess.check_output(["msiinfo", "export", output, "Upgrade"])
    (work / "Upgrade.idt").write_bytes(upgrade.replace(b"\t2\t\tWIX_DOWNGRADE", b"\t258\t\tWIX_DOWNGRADE"))
    subprocess.run(["msibuild", output, "-i", "Upgrade.idt"], cwd=work, check=True)
    return output


def verify(msi, root, version, arch):
    def rows(table):
        lines = subprocess.check_output(["msiinfo", "export", msi, table], text=True).splitlines()
        return [dict(zip(lines[0].split("\t"), line.split("\t"))) for line in lines[3:]]
    summary = subprocess.check_output(["msiinfo", "suminfo", msi], text=True)
    template = "x64" if arch == "x64" else "Arm64"
    require(f"Template: {template};1033" in summary and "Version: 500 " in summary, "Wrong MSI platform")
    props = {row["Property"]: row["Value"] for row in rows("Property")}
    require(props["ProductVersion"] == version and props["ALLUSERS"] == "1" and
            props["UpgradeCode"] == "{" + str(FAMILY).upper() + "}" and
            props["ProductCode"] == "{" + guid(f"{version}/{arch}") + "}", "Wrong MSI identity")
    actions = {row["Action"]: int(row["Sequence"]) for row in rows("InstallExecuteSequence")}
    require(actions["FindRelatedProducts"] < actions["LaunchConditions"] and
            actions["InstallInitialize"] < actions["RemoveExistingProducts"] < actions["ProcessComponents"],
            "Incorrect major upgrade order")
    require({(r["VersionMin"], r["VersionMax"], r["Attributes"]) for r in rows("Upgrade")} ==
            {(version, "", "258"), ("", version, "1")} and
            any(r["Condition"] == "NOT WIX_DOWNGRADE_DETECTED" for r in rows("LaunchCondition")),
            "Missing downgrade protection")
    require(not rows("CustomAction") and not rows("ServiceInstall") and not rows("Registry") and
            [r["Directory_"] for r in rows("Shortcut")] == ["ProgramMenuFolder"], "Unexpected installation action")
    expected = {f.relative_to(root): digest(f) for f in root.rglob("*") if f.is_file()}
    require(len(rows("File")) == len(rows("Component")) == len(expected) and
            all(int(r["Attributes"]) & 256 for r in rows("Component")), "Missing 64-bit component")
    check = root.parent / "check"
    subprocess.run(["msiextract", "-C", check, msi], stdout=subprocess.DEVNULL, check=True)
    actual = {f.relative_to(check / "Foldreach"): digest(f) for f in check.rglob("*") if f.is_file()}
    require(actual == expected, "Extracted MSI does not match the complete input ZIP")
    print(f"PASS {arch} MSI {version} · {len(actual)} files · verified upgrade tables and all payload bytes")


def verify_authenticode(file, args):
    trust = ["-CAfile", args.ca_file] if args.ca_file else []
    subprocess.run(["osslsigncode", "verify", *trust, "-require-leaf-hash", "sha256:" + args.sha256,
                    "-in", file], check=True, stdout=subprocess.DEVNULL)


def sign(file, args, password):
    target = file.with_name("signed-" + file.name)
    timestamp = ["-ts", args.timestamp_url] if args.timestamp_url else []
    subprocess.run(["osslsigncode", "sign", "-h", "sha256", "-pkcs12", args.pfx, "-readpass", "-",
                    "-n", "Foldreach", *timestamp, "-in", file, "-out", target],
                   input=password, check=True, stdout=subprocess.DEVNULL)
    verify_authenticode(target, args)
    target.replace(file)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="Windows ZIP directory")
    parser.add_argument("output", type=Path, help="New MSI directory")
    parser.add_argument("--verify-only", action="store_true")
    parser.add_argument("--arch", choices=MACHINES)
    parser.add_argument("--pfx", type=Path, help="opt in to signing both executables and MSI, password via stdin")
    parser.add_argument("--sha256", help="required SHA-256 fingerprint of the signing certificate")
    parser.add_argument("--ca-file", type=Path, help="explicit trust roots for verification, e.g. an internal PKI")
    parser.add_argument("--timestamp-url", help="explicitly request an RFC 3161 timestamp from this HTTPS endpoint")
    args = parser.parse_args()
    if args.pfx or args.sha256 or args.ca_file or args.timestamp_url:
        require(re.fullmatch("[0-9a-fA-F]{64}", args.sha256 or ""), "Missing certificate pin")
        require(not args.timestamp_url or re.fullmatch(r"https://[a-zA-Z0-9.-]+(?:/[^?# ]*)?", args.timestamp_url),
                "Expected HTTPS timestamp service")
        if args.verify_only:
            require(not args.pfx and not args.timestamp_url, "Verification never takes a private key")
        else:
            require(args.pfx and args.pfx.is_file() and args.folder.resolve() != args.output.resolve(),
                    "Provide a PFX file and a separate output directory for signed packages")
            secret = getpass.getpass("PFX 密码") if sys.stdin.isatty() else sys.stdin.readline().rstrip("\r\n")
            require(secret and "\0" not in secret, "Missing signing password")
            password = (secret + "\n").encode()
            if not args.timestamp_url:
                print("No RFC 3161 timestamp requested. This is a local signing test.")
    version = load()["version"]
    if not args.verify_only:
        args.output.mkdir(parents=True, exist_ok=True)
    for arch in [args.arch] if args.arch else MACHINES:
        base = f"Foldreach-{version}-windows-{arch}"
        target = args.output / (base + ".msi")
        with tempfile.TemporaryDirectory() as path:
            root = unpack(args.folder / (base + ".zip"), Path(path), version, arch)
            programs = [root / "Foldreach.exe", root / "resources/app/native/foldreach-input.exe"]
            if args.verify_only:
                if args.sha256:
                    for file in [target, *programs]:
                        verify_authenticode(file, args)
                verify(target, root, version, arch)
                continue
            require(not target.exists(), f"Refusing to replace {target}")
            zip_target = target.with_suffix(".zip")
            if args.pfx:
                require(not zip_target.exists(), f"Refusing to replace {zip_target}")
                for file in programs:
                    sign(file, args, password)
            msi = installer(root, version, arch)
            if args.pfx:
                sign(msi, args, password)
            verify(msi, root, version, arch)
            with tempfile.TemporaryDirectory(dir=args.output) as temporary:
                staged = Path(temporary) / target.name
                shutil.copyfile(msi, staged)
                if args.pfx:
                    archive = shutil.make_archive(str(staged.with_suffix("")), "zip", root.parent, root.name)
                    Path(archive).rename(zip_target)
                staged.rename(target)


if __name__ == "__main__":
    main()
