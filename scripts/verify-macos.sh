#!/bin/bash
set -euo pipefail
app="${1:-dist/Foldreach.app}"
framework="$app/Contents/Frameworks/WebRTC.framework"
codesign --verify --deep --strict "$app"
executable="$app/Contents/MacOS/Foldreach"
test -x "$executable"
test -x "$framework/WebRTC"
signature="$(codesign -dvv "$app" 2>&1)"
if grep -q 'flags=.*runtime' <<<"$signature"; then
    team="$(sed -n 's/^TeamIdentifier=//p' <<<"$signature")"
    rtcTeam="$(codesign -dvv "$framework" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
    if [[ -z "$team" || "$team" == 'not set' || "$team" != "$rtcTeam" ]]; then
        echo 'Hardened runtime requires matching signing teams for Foldreach and WebRTC.' >&2
        exit 1
    fi
fi
for arch in $(lipo -archs "$executable"); do
    lipo "$framework/WebRTC" -verify_arch "$arch"
done
