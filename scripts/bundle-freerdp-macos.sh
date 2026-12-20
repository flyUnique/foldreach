#!/usr/bin/env bash
set -euo pipefail

app="${1:?usage: bundle-freerdp-macos.sh Foldreach.app [MacFreeRDP.app]}"
source="${2:-${FOLDREACH_FREERDP_APP:-}}"
if [[ -z "$source" ]]; then
    echo 'Set FOLDREACH_FREERDP_APP to the built MacFreeRDP.app.' >&2
    exit 2
fi
if [[ ! -x "$source/Contents/MacOS/MacFreeRDP" ]]; then
    echo "Invalid FreeRDP app: $source" >&2
    exit 1
fi

helpers="$app/Contents/Helpers"
mkdir -p "$helpers"
ditto --norsrc "$source" "$helpers/mfreerdp.app"

# FreeRDP itself is linked statically. If the build picked up an external
# OpenSSL or codec dylib, copy it into the helper bundle and rewrite only that
# helper's load path so the installed Foldreach package is self-contained.
frameworks="$helpers/mfreerdp.app/Contents/Frameworks"
mkdir -p "$frameworks"
queue=("$helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP")
processed=""
while [[ "${#queue[@]}" -gt 0 ]]; do
    binary="${queue[0]}"
    queue=("${queue[@]:1}")
    case $'\n'"$processed"$'\n' in *$'\n'"$binary"$'\n'*) continue ;; esac
    processed+="$binary"$'\n'
    dependencies="$(otool -L "$binary" 2>/dev/null || true)"
    while IFS= read -r dependency; do
        [[ -n "$dependency" ]] || continue
        case "$dependency" in
            /System/Library/*|/usr/lib/*|/Library/Apple/*|@*) continue ;;
        esac
        [[ -f "$dependency" ]] || { echo "Missing FreeRDP dependency: $dependency" >&2; exit 1; }
        name="$(basename "$dependency")"
        bundled="$frameworks/$name"
        if [[ ! -e "$bundled" ]]; then
            ditto --norsrc "$dependency" "$bundled"
            install_name_tool -id "@loader_path/$name" "$bundled"
            queue+=("$bundled")
        fi
        if [[ "$binary" == "$frameworks"/* ]]; then
            replacement="@loader_path/$name"
        else
            replacement="@loader_path/../Frameworks/$name"
        fi
        install_name_tool -change "$dependency" "$replacement" "$binary"
    done < <(printf '%s\n' "$dependencies" | tail -n +2 | awk '{print $1}')
done

for dylib in "$frameworks"/*.dylib; do
    [[ -e "$dylib" ]] || continue
    codesign --force --sign - --timestamp=none "$dylib"
done
codesign --force --sign - --timestamp=none "$helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
codesign --force --sign - --timestamp=none "$helpers/mfreerdp.app"
test -x "$helpers/mfreerdp.app/Contents/MacOS/MacFreeRDP"
printf 'Embedded FreeRDP %s\n' "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$helpers/mfreerdp.app/Contents/Info.plist" 2>/dev/null || printf 'unknown')"
