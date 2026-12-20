#!/usr/bin/env python3
"""Package an existing universal Mac app or archive iOS from source. Never enables provisioning or store upload."""
import argparse
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

from version import ROOT, load


def run(*args):
    subprocess.run(args, cwd=ROOT, check=True)


def capture(*args):
    return subprocess.check_output(args, cwd=ROOT)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def metadata(app, platform):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    product = load()
    require(info["CFBundleIdentifier"] == "app.foldreach." + platform and
            info["CFBundleShortVersionString"] == product["version"] and
            info["CFBundleVersion"] == str(product["build"]), "Unexpected Apple bundle ID, version or build")


def verify_signature(item):
    run("codesign", "--verify", "--all-architectures", "--deep", "--strict", item)


def entitlements(app):
    data = capture("codesign", "-d", "--entitlements", "-", "--xml", app)
    return plistlib.loads(data) if data else {}


def verify_mac(app, identity):
    metadata(app / "Contents", "mac")
    run(ROOT / "scripts/verify-macos.sh", app)
    framework = app / "Contents/Frameworks/WebRTC.framework"
    for file in [app / "Contents/MacOS/Foldreach", framework / "WebRTC"]:
        for arch in ("arm64", "x86_64"):
            run("lipo", file, "-verify_arch", arch)
    for item in (framework, app):
        verify_signature(item)
        if not identity:
            continue
        for arch in ("x86_64", "arm64"):
            details = subprocess.check_output(["codesign", "-dvvv", "--arch", arch, item],
                                              stderr=subprocess.STDOUT, text=True)
            require("Authority=" + identity in details and "TeamIdentifier=" + identity[-11:-1] in details
                    and "Timestamp=" in details and re.search("flags=.*runtime", details),
                    "Missing Developer ID, team, timestamp or hardened runtime")
        rights = entitlements(item)
        require(not rights.get("com.apple.security.get-task-allow") and
                not rights.get("com.apple.security.cs.disable-library-validation"), "Unsafe distribution entitlements")


def notarize(submission, item, profile):
    # Only an explicit --notary-profile reaches Apple's notary service. No passwords on the command line.
    result = plistlib.loads(capture("xcrun", "notarytool", "submit", submission, "--keychain-profile",
                                   profile, "--wait", "--output-format", "plist"))
    require(result.get("status") == "Accepted", "Apple did not accept the notarization request")
    run("xcrun", "stapler", "staple", item)
    run("xcrun", "stapler", "validate", item)


def macos(args, destination):
    require(not args.notary_profile or args.identity, "Notarization requires a Developer ID Application identity")
    if args.identity:
        require(re.fullmatch(r"Developer ID Application: .+ \([A-Z0-9]{10}\)", args.identity),
                "Pass the full Developer ID Application identity including the team ID")
    verify_mac(args.app, None)
    folder = destination / "image"
    folder.mkdir()
    app = folder / "Foldreach.app"
    run("ditto", args.app, app)
    if args.identity:
        # Do not preserve debug entitlements from the input ad hoc development bundle.
        for item in (app / "Contents/Frameworks/WebRTC.framework", app):
            run("codesign", "--force", "--sign", args.identity, "--options", "runtime", "--timestamp", item)
        verify_mac(app, args.identity)
    if args.notary_profile:
        submission = destination / "submission.zip"
        run("ditto", "-c", "-k", "--keepParent", "--sequesterRsrc", app, submission)
        notarize(submission, app, args.notary_profile)
        submission.unlink()
        run("spctl", "--assess", "--type", "execute", app)
    status = "" if args.notary_profile else ("-signed" if args.identity else "-local")
    name = f"Foldreach-{load()['version']}-macOS{status}"
    archive = destination / (name + ".zip")
    resource_mode = "--sequesterRsrc" if args.notary_profile else "--norsrc"
    run("ditto", "-c", "-k", "--keepParent", resource_mode, app, archive)
    with tempfile.TemporaryDirectory() as tmp:
        run("ditto", "-x", "-k", archive, tmp)
        copy = Path(tmp) / "Foldreach.app"
        verify_mac(copy, args.identity)
        if args.notary_profile:
            run("xcrun", "stapler", "validate", copy)
    if args.dmg:
        (folder / "Applications").symlink_to("/Applications")
        dmg = destination / (name + ".dmg")
        run("hdiutil", "create", "-quiet", "-volname", "Foldreach", "-srcfolder", folder,
            "-format", "UDZO", "-fs", "HFS+", dmg)
        if args.identity:
            run("codesign", "--sign", args.identity, "--timestamp", dmg)
            run("codesign", "--verify", "--strict", dmg)
        if args.notary_profile:
            notarize(dmg, dmg, args.notary_profile)
            run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
        run("hdiutil", "verify", "-quiet", dmg)
    shutil.rmtree(folder)


def verify_ios(ipa, team, method):
    with tempfile.TemporaryDirectory() as tmp:
        run("ditto", "-x", "-k", ipa, tmp)
        app = Path(tmp) / "Payload/Foldreach.app"
        metadata(app, "ios")
        verify_signature(app)
        verify_signature(app / "Frameworks/WebRTC.framework")
        rights = entitlements(app)
        profile = plistlib.loads(capture("security", "cms", "-D", "-i", app / "embedded.mobileprovision"))
        allowed = profile["Entitlements"]
        identifier = rights["application-identifier"]
        require(identifier in {f"{prefix}.app.foldreach.ios" for prefix in profile["ApplicationIdentifierPrefix"]}
                and allowed["application-identifier"] == identifier and team in profile["TeamIdentifier"]
                and rights["com.apple.developer.team-identifier"] == team
                and profile["ExpirationDate"] > datetime.now(timezone.utc).replace(tzinfo=None), "Incorrect or expired provisioning profile")
        if method != "debugging":
            require(not rights.get("get-task-allow") and not allowed.get("get-task-allow"),
                    "Distribution app is debuggable")
        if method == "app-store-connect":
            require(not profile.get("ProvisionedDevices") and not profile.get("ProvisionsAllDevices"),
                    "Expected an App Store Connect distribution profile")


def ios(args, destination):
    require(not args.method or args.team, "IPA export requires a team ID")
    require(not args.team or re.fullmatch("[A-Z0-9]{10}", args.team), "Invalid Apple team ID")
    method = args.method or "app-store-connect"
    base = f"Foldreach-{load()['version']}-iOS"
    archive = destination / (base + ("" if args.team else "-unsigned") + ".xcarchive")
    signing = ["CODE_SIGN_STYLE=Automatic", "DEVELOPMENT_TEAM=" + args.team] if args.team else ["CODE_SIGNING_ALLOWED=NO"]
    run("xcodebuild", "-project", "Foldreach.xcodeproj", "-scheme", "Foldreach iOS", "-configuration", "Release",
        "-destination", "generic/platform=iOS", "-derivedDataPath", ROOT / ".build/Release", "-archivePath", archive,
        "-disableAutomaticPackageResolution", "-skipPackageUpdates", *signing, "archive")
    app = archive / "Products/Applications/Foldreach.app"
    metadata(app, "ios")
    for binary in (app / "Foldreach", app / "Frameworks/WebRTC.framework/WebRTC"):
        run("lipo", binary, "-verify_arch", "arm64")
    if not args.team:
        # dSYMs and their source paths stay in the private Xcode archive.
        with tempfile.TemporaryDirectory(dir=destination) as tmp:
            public = Path(tmp) / archive.name
            public.mkdir()
            for item in ("Info.plist", "Products", "Signatures"):
                if (archive / item).exists():
                    run("ditto", "--norsrc", archive / item, public / item)
            run("ditto", "-c", "-k", "--keepParent", "--norsrc", public, destination / (archive.name + ".zip"))
        return
    verify_signature(app)
    with tempfile.TemporaryDirectory() as tmp:
        options = Path(tmp) / "ExportOptions.plist"
        options.write_bytes(plistlib.dumps({"destination": "export", "method": method, "teamID": args.team,
                                            "signingStyle": "automatic", "manageAppVersionAndBuildNumber": False}))
        exported = Path(tmp) / "export"
        run("xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", exported,
            "-exportOptionsPlist", options)
        apps = list(exported.glob("*.ipa"))
        require(len(apps) == 1, "Expected exactly one IPA")
        verify_ios(apps[0], args.team, method)
        shutil.copyfile(apps[0], destination / (base + "-" + method + ".ipa"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(required=True)
    mac = modes.add_parser("macos", help="local ZIP by default, optional signing, notarization and DMG")
    mac.add_argument("--app", type=Path, default=ROOT / "dist/Foldreach.app")
    mac.add_argument("--identity")
    mac.add_argument("--notary-profile", help="explicitly submit to Apple using this Keychain profile")
    mac.add_argument("--dmg", action="store_true")
    mac.set_defaults(build=macos)
    mobile = modes.add_parser("ios", help="unsigned archive by default, or signed local IPA with --team")
    mobile.add_argument("--team")
    mobile.add_argument("--method", choices=["app-store-connect", "release-testing", "debugging"])
    mobile.set_defaults(build=ios)
    for mode in (mac, mobile):
        mode.add_argument("output", type=Path, help="new directory")
    args = parser.parse_args()
    if args.build == macos:
        args.app = args.app.resolve()
    require(not args.output.exists() and not args.output.is_symlink(), "Choose a fresh output directory")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output.parent.resolve()) as tmp:
        args.build(args, Path(tmp))
        Path(tmp).rename(args.output)
    print("PASS", args.output)


if __name__ == "__main__":
    main()
