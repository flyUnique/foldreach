#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/electron
while read -r checksum artifact; do
    archive="${artifact#\*}"
    version="${archive#electron-}"
    version="${version%%-*}"
    [[ "$archive" == "electron-$version-${1:-*}.zip" || $# == 0 ]] || continue
    destination=".build/electron/$archive"
    if ! printf '%s  %s\n' "$checksum" "$destination" | shasum -a 256 -c - > /dev/null 2>&1; then
        curl -fsSL --retry 3 --max-time 600 "https://github.com/electron/electron/releases/download/$version/$archive" -o "$destination.tmp"
        printf '%s  %s\n' "$checksum" "$destination.tmp" | shasum -a 256 -c -
        mv "$destination.tmp" "$destination"
    fi
    printf '%s  %s\n' "$checksum" "$destination" | shasum -a 256 -c -
done < desktop/runtime.sha256
