#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
if [[ "${FOLDREACH_SKIP_FREERDP:-0}" == 1 ]]; then
    build_freerdp=0
else
    build_freerdp=1
fi
xcodebuild -project Foldreach.xcodeproj -scheme 'Foldreach Mac' -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath .build/Xcode \
    -disableAutomaticPackageResolution -skipPackageUpdates \
    FOLDREACH_BUILD_FREERDP="$build_freerdp" build
app=".build/Xcode/Build/Products/Release/Foldreach.app"
scripts/verify-macos.sh "$app"
if [[ "${FOLDREACH_SKIP_FREERDP:-0}" != 1 && ! -x "$app/Contents/Helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP" ]]; then
    scripts/embed-freerdp-macos.sh "$app"
fi
work="$(mktemp -d "$PWD/dist/package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
ditto --norsrc "$app" "$work/Foldreach.app"
mkdir -p "$work/Foldreach.app/Contents/Resources"
cp LICENSE NOTICE "$work/Foldreach.app/Contents/Resources/"
if [[ -d "$work/Foldreach.app/Contents/Helpers/mfreerdp.app" ]]; then
    codesign --verify --deep --strict "$work/Foldreach.app/Contents/Helpers/mfreerdp.app"
fi
# Keep the Xcode dSYM locally. A distribution binary must not expose the build machine's object paths.
binary="$work/Foldreach.app/Contents/MacOS/Foldreach"
codesign --remove-signature "$binary"
xcrun strip -S "$binary"
node scripts/update-config.cjs "$work/Foldreach.app/Contents/Resources/update-config.json"
codesign --force --sign - --timestamp=none "$work/Foldreach.app"
scripts/verify-macos.sh "$work/Foldreach.app"
ditto -c -k --keepParent --norsrc "$work/Foldreach.app" "$work/Foldreach-macOS.zip"
if [[ -e dist/Foldreach.app ]]; then mv dist/Foldreach.app "$work/old.app"; fi
mv "$work/Foldreach.app" dist/
mv "$work/Foldreach-macOS.zip" dist/
scripts/verify-macos.sh dist/Foldreach.app
printf '%s  Foldreach-macOS.zip\n' "$(shasum -a 256 dist/Foldreach-macOS.zip | awk '{print $1}')" > dist/Foldreach-macOS.zip.sha256
shasum -a 256 dist/Foldreach-macOS.zip
