#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
xcodebuild -project Foldreach.xcodeproj -scheme 'Foldreach Mac' -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath .build/Xcode \
    -disableAutomaticPackageResolution -skipPackageUpdates build
app=".build/Xcode/Build/Products/Release/Foldreach.app"
scripts/verify-macos.sh "$app"
work="$(mktemp -d "$PWD/dist/package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
ditto --norsrc "$app" "$work/Foldreach.app"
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
shasum -a 256 dist/Foldreach-macOS.zip
