#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
configuration="${FOLDREACH_MAC_CONFIGURATION:-Debug}"
derived="${FOLDREACH_MAC_DERIVED_DATA:-.build/Xcode-Dev}"
output="${FOLDREACH_MAC_DEV_OUTPUT:-dist/Foldreach-macOS-dev.zip}"

mkdir -p dist
if [[ -e "$output" ]]; then
    echo "Refusing to overwrite existing output: $output" >&2
    exit 2
fi

if [[ "${FOLDREACH_MAC_SKIP_BUILD:-0}" != 1 ]]; then
    xcodebuild -project Foldreach.xcodeproj -scheme 'Foldreach Mac' -configuration "$configuration" \
        -destination 'generic/platform=macOS' -derivedDataPath "$derived" \
        -disableAutomaticPackageResolution -skipPackageUpdates build
fi

app="$derived/Build/Products/$configuration/Foldreach.app"
helper="$app/Contents/Helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
test -x "$helper"
scripts/verify-macos.sh "$app"

host_arch="$(uname -m)"
case " $(lipo -archs "$helper") " in
    *" $host_arch "*) ;;
    *) echo "Embedded FreeRDP does not contain host architecture $host_arch" >&2; exit 1 ;;
esac

work="$(mktemp -d "$PWD/dist/macos-dev.XXXXXX")"
trap 'rm -rf "$work"' EXIT
ditto --norsrc "$app" "$work/Foldreach.app"
scripts/verify-macos.sh "$work/Foldreach.app"
ditto -c -k --keepParent --norsrc "$work/Foldreach.app" "$output"
printf '%s  %s\n' "$(shasum -a 256 "$output" | awk '{print $1}')" "$(basename "$output")" > "$output.sha256"
shasum -a 256 "$output"
