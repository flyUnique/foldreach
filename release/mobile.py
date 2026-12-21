#!/usr/bin/env python3
"""Stage and verify local distribution bundles. Signing is opt-in and never submits a package."""
import argparse
import getpass
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from zipfile import ZipFile

from version import ROOT, load

BUNDLE = "org.foldreach.controller"
WEB = ["app.js", "app.css", "icon.png", "index.html", "NOTICE.txt"]
LEGAL = ["LICENSE", "NOTICE"]


def require(value, message):
    if not value:
        raise ValueError(message)


def assets(package, prefix):
    for name in WEB:
        require(package.read(prefix + name) == (ROOT / "web/build" / name).read_bytes(),
                f"Stale client asset {name}")


def legal(package, prefix):
    for name in LEGAL:
        require(package.read(prefix + name) == (ROOT / name).read_bytes(),
                f"Stale legal asset {name}")


def android_check(files, product):
    sdk = Path(os.getenv("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
    tools = sdk / "build-tools" / os.getenv("ANDROID_BUILD_TOOLS", "36.0.0")
    apk, bundle = files
    subprocess.run([tools / "zipalign", "-c", "-P", "16", "4", apk], check=True)
    with ZipFile(apk) as android, ZipFile(bundle) as play, tempfile.TemporaryDirectory() as tmp:
        assets(android, "assets/")
        legal(android, "assets/")
        assets(play, "base/assets/")
        legal(play, "base/assets/")
        require(android.read("classes.dex") == play.read("base/dex/classes.dex"), "APK and AAB differ")
        # aapt2 reads protobuf manifests when packaged alongside resources.pb at the archive root.
        check = Path(tmp) / "base.apk"
        with ZipFile(check, "w") as archive:
            archive.writestr("AndroidManifest.xml", play.read("base/manifest/AndroidManifest.xml"))
            archive.writestr("resources.pb", play.read("base/resources.pb"))
        for file in [apk, check]:
            report = subprocess.check_output([tools / "aapt2", "dump", "badging", file], text=True)
            expected = f"package: name='{BUNDLE}' versionCode='{product['build']}' versionName='{product['version']}'"
            require(report.startswith(expected) and "application-debuggable" not in report, "Wrong Android release")
    return tools


def android_sign(args, files, signed, tools):
    jdk = Path(os.environ["JAVA_HOME"]) / "bin"
    secret = getpass.getpass("密钥库密码（密钥使用相同密码）") if sys.stdin.isatty() else sys.stdin.readline().rstrip("\r\n")
    require(secret and "\0" not in secret, "Missing signing password")
    password = (secret + "\n").encode()
    # No credentials in argv or the environment. Do not include signing utility output in exception logs.
    def run(command, stdin=password):
        result = subprocess.run(command, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        require(result.returncode == 0, f"{Path(command[0]).name} failed, check credentials and signing material")
        return result.stdout
    keystore = ["-keystore", args.keystore]
    certificate = run([jdk / "keytool", "-exportcert", *keystore, "-alias", args.alias])
    require(hashlib.sha256(certificate).hexdigest() == args.sha256, "Wrong signing certificate")
    apk, aab = signed
    run([tools / "apksigner", "sign", "--ks", args.keystore, "--ks-key-alias", args.alias,
         "--ks-pass", "stdin", "--key-pass", "stdin", "--v4-signing-enabled", "false", "--out", apk, files[0]],
        password * 2)
    report = run([tools / "apksigner", "verify", "--verbose", "--print-certs", apk], b"").decode()
    require("Signer #1 certificate SHA-256 digest: " + args.sha256 in report and
            re.search(r"Verified using v[23] scheme .*: true", report), "APK signature mismatch")
    run([jdk / "jarsigner", *keystore, "-signedjar", aab, files[1], args.alias])
    run([jdk / "jarsigner", "-verify", "-strict", *keystore, "-storepass:file", "/dev/stdin", aab, args.alias])


def harmony_check(files, product):
    standalone, bundle = files
    with ZipFile(bundle) as pack, ZipFile(standalone) as hap:
        summary = json.loads(pack.read("pack.info"))["summary"]
        require(summary["app"]["bundleName"] == BUNDLE and summary["app"]["version"] ==
                {"code": product["build"], "name": product["version"]}, "Wrong APP identity")
        require([name for name in pack.namelist() if name.endswith(".hap")] == ["entry-default.hap"],
                "Unexpected APP modules")
        with ZipFile(io.BytesIO(pack.read("entry-default.hap"))) as embedded:
            for package in (hap, embedded):
                meta = json.loads(package.read("module.json"))["app"]
                require(meta["bundleName"] == BUNDLE and not meta["debug"] and meta["buildMode"] == "release"
                        and meta["versionCode"] == product["build"] and meta["versionName"] == product["version"],
                        "Wrong HAP identity, version or mode")
                assets(package, "resources/rawfile/client/")
                legal(package, "resources/rawfile/")
            require(hap.read("ets/modules.abc") == embedded.read("ets/modules.abc"), "HAP and APP differ")
        return str(summary["modules"][0]["apiVersion"]["compatible"])


def harmony_sign(args, files, signed, level):
    studio = Path(os.getenv("DEVECO_STUDIO_HOME", "/Applications/DevEco-Studio.app/Contents"))
    sdk = Path(os.getenv("DEVECO_SDK_HOME", studio / "sdk"))
    jar = sdk / "default/openharmony/toolchains/lib/hap-sign-tool.jar"
    require(jar.is_file() and args.keystore.suffix == ".p12" and
            all(args.keystore.with_suffix(ext).is_file() for ext in (".cer", ".p7b")), "Missing SDK or key material")
    java = Path(os.environ["JAVA_HOME"]) / "bin/java"
    with tempfile.TemporaryDirectory() as private:
        result = subprocess.run([java, "-cp", jar, ROOT / "release/HarmonySigner.java", args.keystore,
                                 args.alias, args.sha256, private, level, *files, *signed])
        require(result.returncode == 0, "Could not sign and verify HarmonyOS release")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=["android", "harmonyos"])
    parser.add_argument("output", type=Path, help="new directory")
    parser.add_argument("--keystore", type=Path)
    parser.add_argument("--alias")
    parser.add_argument("--sha256", help="pinned signing certificate SHA-256 (64 hex digits)")
    args = parser.parse_args()
    signing = any(value is not None for value in (args.keystore, args.alias, args.sha256))
    if signing:
        require(args.keystore and args.keystore.is_file() and not args.keystore.resolve().is_relative_to(ROOT)
                and re.fullmatch("[a-zA-Z0-9][a-zA-Z0-9._-]*", args.alias or "")
                and re.fullmatch("[a-fA-F0-9]{64}", args.sha256 or ""),
                "Provide an external keystore, alias and pinned certificate fingerprint together")
        args.keystore = args.keystore.resolve()
        args.sha256 = args.sha256.lower()
    product = load()
    if args.platform == "android":
        folder = ROOT / "android/app/build/outputs"
        files = [folder / "apk/release/app-release-unsigned.apk", folder / "bundle/release/app-release.aab"]
        check, sign = android_check, android_sign
    else:
        folder = ROOT / "harmonyos"
        files = [folder / "entry/build/default/outputs/default/entry-default-unsigned.hap",
                 folder / "build/outputs/default/harmonyos-default-unsigned.app"]
        check, sign = harmony_check, harmony_sign
    settings = check(files, product)
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh output directory")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    base = f"Foldreach-{product['version']}-{args.platform}" + ("" if signing else "-unsigned")
    with tempfile.TemporaryDirectory(dir=args.output.parent) as stage:
        output = [Path(stage) / (base + file.suffix) for file in files]
        if signing:
            sign(args, files, output, settings)
        else:
            for source, target in zip(files, output):
                shutil.copyfile(source, target)
        check(output, product)
        Path(stage).rename(args.output)
    print("PASS", base, "and matching client assets")


if __name__ == "__main__":
    main()
