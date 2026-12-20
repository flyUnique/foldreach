#!/usr/bin/env bash
# Only use temporary installations and isolated home directories, including optional DMG and simulator checks.
set -euo pipefail
cd "$(dirname "$0")/.."
dmg=0
simulator=0
for option in "$@"; do
    case "$option" in
        --simulator) simulator=1;;
        --dmg) dmg=1;;
        *) echo "Usage: $0 [--dmg] [--simulator]" >&2;exit 2;;
    esac
done
mountpoint=""
mkdir -p .build/cross
stage="$(mktemp -d "$PWD/.build/cross/apple-launch-XXXXXX")"
mac_pid=""
sim_id=""
cleanup() {
    if [[ -n "$mac_pid" ]] && kill -0 "$mac_pid" 2>/dev/null; then
        kill -TERM "$mac_pid" 2>/dev/null || :
        wait "$mac_pid" || :
    fi
    if [[ -n "$sim_id" ]]; then
        xcrun simctl shutdown "$sim_id" >/dev/null 2>&1 || :
        xcrun simctl delete "$sim_id"
    fi
    if [[ -n "$mountpoint" ]]; then
        hdiutil detach -quiet "$mountpoint" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT

check_book() {
    local pid="$1" data="$2/Library/Application Support/Foldreach/devices-v2.json"
    for attempt in {1..80}; do
        kill -0 "$pid"
        if [[ -s "$data" ]]; then break; fi
        sleep .25
    done
    test -s "$data"
    test "$(stat -f '%Lp' "$data")" == 600
    test "$(stat -f '%Lp' "$(dirname "$data")")" == 700
}

exercise_mac() {
    local app="$1" home="$2"
    scripts/verify-macos.sh "$app"
    codesign --verify --deep --strict "$app/Contents/Frameworks/WebRTC.framework"
    cmp "$app/Contents/MacOS/Foldreach" dist/Foldreach.app/Contents/MacOS/Foldreach
    cmp "$app/Contents/Frameworks/WebRTC.framework/WebRTC" dist/Foldreach.app/Contents/Frameworks/WebRTC.framework/WebRTC

    mkdir -m 0700 "$home"
    # Foundation canonicalizes /private/var to /var. Verify both paths before launching the app.
    HOME="$home" CFFIXED_USER_HOME="$home" xcrun swift -e '
    import Foundation
    func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }
    let expected = canonical(CommandLine.arguments[1])
    guard canonical(NSHomeDirectory()) == expected,
          canonical(URL.applicationSupportDirectory.path) == expected + "/Library/Application Support"
    else {
        FileHandle.standardError.write(Data("Refusing to start outside the isolated test home.\n".utf8))
        exit(1)
    }' "$home"
    HOME="$home" CFFIXED_USER_HOME="$home" "$app/Contents/MacOS/Foldreach" > /dev/null 2>&1 &
    mac_pid=$!
    check_book "$mac_pid" "$home"
    if lsof -a -nP -iTCP:46172 -sTCP:LISTEN -p "$mac_pid" >/dev/null 2>&1; then
        echo 'Unexpected listener on first startup' >&2
        exit 1
    fi
    xcrun swift -e '
    import AppKit
    guard let app = NSRunningApplication(processIdentifier: Int32(CommandLine.arguments[1])!),
          app.bundleIdentifier == "app.foldreach.mac", app.isFinishedLaunching, app.terminate()
    else { exit(1) }' "$mac_pid"
    wait "$mac_pid"
    mac_pid=""
}

ditto -x -k dist/Foldreach-macOS.zip "$stage"
exercise_mac "$stage/Foldreach.app" "$stage/home"
echo 'PASS Mac ZIP, app and framework, isolated book, no initial listener and normal termination.'

if [[ "$dmg" == 1 ]]; then
    version="$(python3 -B release/version.py --print version)"
    image="$PWD/dist/macos/Foldreach-$version-macOS-local.dmg"
    mkdir "$stage/mount"
    hdiutil verify -quiet "$image"
    hdiutil attach -readonly -nobrowse -noautoopen -quiet -mountpoint "$stage/mount" "$image"
    mountpoint="$stage/mount"
    [[ "$(readlink "$mountpoint/Applications")" == /Applications ]]
    # Install to a private, empty test directory. Never modify /Applications.
    ditto "$mountpoint/Foldreach.app" "$stage/installed/Foldreach.app"
    hdiutil detach -quiet "$mountpoint"
    mountpoint=""
    exercise_mac "$stage/installed/Foldreach.app" "$stage/dmg-home"
    echo 'PASS Mac DMG read-only mount, Applications link, copied app signature, startup and shutdown.'
fi

if [[ "$simulator" == 1 ]]; then
    app="$PWD/.build/Xcode/Build/Products/Debug-iphonesimulator/Foldreach.app"
    codesign --verify --deep --strict "$app"
    codesign --verify --strict "$app/Frameworks/WebRTC.framework"
    sim_id="$(xcrun simctl create "FoldreachQA-$$" "${FOLDREACH_SIM_DEVICE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro}" \
        "${FOLDREACH_SIM_RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-2}")"
    xcrun simctl bootstatus "$sim_id" -b >/dev/null
    xcrun simctl install "$sim_id" "$app"
    launch="$(xcrun simctl launch "$sim_id" app.foldreach.ios)"
    pid="${launch##*: }"
    [[ "$pid" =~ ^[0-9]+$ ]]
    check_book "$pid" "$(xcrun simctl get_app_container "$sim_id" app.foldreach.ios data)"
    kill -0 "$pid"
    xcrun simctl terminate "$sim_id" app.foldreach.ios
    echo 'PASS iOS simulator app and framework, startup and isolated book.'
fi
