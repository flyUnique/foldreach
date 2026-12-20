#!/usr/bin/env bash
# Two disposable package ids on this project's test emulator. Does not clear an installed book.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${ANDROID_SERIAL:-}" =~ ^emulator-[0-9]+$ ]]
[[ "$(adb -s "$ANDROID_SERIAL" emu avd name | tr -d '\r' | head -n 1)" == FoldreachQA ]]
mkdir -p .build/cross
work="$(mktemp -d "$PWD/.build/cross/test-documents-XXXXXX")"
installed=()
cleanup() {
    for package in "${installed[@]}"; do adb -s "$ANDROID_SERIAL" uninstall "$package" >/dev/null || true; done
    rm -rf "$work"
}
trap cleanup EXIT
ln -s "$PWD/web" "$work/web"
ln -s "$PWD/Apps" "$work/Apps"
mkdir -p "$work/android/app"
cp -R android/{gradle,gradlew,gradle.properties,build.gradle,settings.gradle} "$work/android/"
cp -R android/app/{build.gradle,proguard-rules.pro,src} "$work/android/app/"
for id in exportqa restoreqa; do
    package="org.foldreach.controller.$id"
    if adb -s "$ANDROID_SERIAL" shell pm path "$package" | grep -q '^package:'; then exit 1; fi
    sed "s/applicationId 'org.foldreach.controller'/applicationId '$package'/" android/app/build.gradle > "$work/android/app/build.gradle"
    sed 's/android:name=".MainActivity"/android:name="org.foldreach.controller.MainActivity"/' android/app/src/main/AndroidManifest.xml > "$work/android/app/src/main/AndroidManifest.xml"
    (cd "$work/android" && ./gradlew --offline assembleDebug)
    adb -s "$ANDROID_SERIAL" install "$work/android/app/build/outputs/apk/debug/app-debug.apk"
    installed+=("$package")
done
(cd web && node tests/android-documents.mjs)
