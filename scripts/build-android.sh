#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -x /usr/libexec/java_home ]]; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 21)"
fi
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$PATH"
tools="$ANDROID_HOME/build-tools/${ANDROID_BUILD_TOOLS:-36.0.0}"
mkdir -p dist/android
(cd android && ./gradlew "$@" testDebugUnitTest lintDebug assembleDebug assemblePreview assembleRelease bundleRelease)
"$tools/apksigner" verify --verbose android/app/build/outputs/apk/preview/app-preview.apk
cp android/app/build/outputs/apk/preview/app-preview.apk dist/android/Foldreach-0.5.2-preview.apk
cp android/app/build/outputs/apk/release/app-release-unsigned.apk dist/android/Foldreach-0.5.2-unsigned.apk
cp android/app/build/outputs/bundle/release/app-release.aab dist/android/Foldreach-0.5.2-unsigned.aab
"$tools/aapt" dump badging dist/android/Foldreach-0.5.2-preview.apk | grep -E '^(package:|sdkVersion:|targetSdkVersion:|application-debuggable)'
