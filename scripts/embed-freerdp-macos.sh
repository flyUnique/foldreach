#!/usr/bin/env bash
set -euo pipefail

app="${1:?usage: embed-freerdp-macos.sh Foldreach.app [MacFreeRDP.app]}"
source="${2:-${FOLDREACH_FREERDP_APP:-}}"
root="$(cd "$(dirname "$0")/.." && pwd)"

if [[ ! -d "$app" || ! -x "$app/Contents/MacOS/Foldreach" ]]; then
    echo "Invalid Foldreach app: $app" >&2
    exit 1
fi

if [[ -z "$source" ]]; then
    architecture="${FOLDREACH_MAC_ARCHITECTURES:-${CURRENT_ARCH:-}}"
    if [[ -z "$architecture" || "$architecture" == "undefined_arch" ]]; then
        architecture="$(uname -m)"
    fi
    cache_architecture="${architecture//;/_}"
    cache_root="${FOLDREACH_FREERDP_ROOT:-$root/.build/freerdp-$cache_architecture}"
    source="$(FOLDREACH_MAC_ARCHITECTURES="$architecture" FOLDREACH_FREERDP_ROOT="$cache_root" "$root/scripts/build-freerdp-macos.sh")"
fi

"$root/scripts/bundle-freerdp-macos.sh" "$app" "$source"
mkdir -p "$app/Contents/Resources"
cp "$root/LICENSE" "$root/NOTICE" "$app/Contents/Resources/"

# Debug builds may contain Xcode's SwiftUI preview and debug dylibs. They are
# generated after the normal target signing phase, so include them before
# sealing the app.
for dylib in "$app/Contents/MacOS/"*.dylib; do
    [[ -f "$dylib" ]] || continue
    codesign --force --sign - --timestamp=none "$dylib"
done

# Xcode signs before this phase. Re-sign the outer bundle after adding helper.
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
test -x "$app/Contents/Helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
printf 'Embedded FreeRDP in %s\n' "$app"
