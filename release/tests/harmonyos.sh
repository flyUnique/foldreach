#!/usr/bin/env bash
# Compile against the actual SDK and reject an invalid profile without consulting a real signing identity.
set -euo pipefail
release="$(cd "$(dirname "$0")/.." && pwd)"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
umask 077
studio="${DEVECO_STUDIO_HOME:-/Applications/DevEco-Studio.app/Contents}"
sdk="${DEVECO_SDK_HOME:-$studio/sdk}"
"${JAVA_HOME:?Use JDK 21}/bin/javac" -proc:none -cp "$sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar" \
    -d "$temporary" "$release/HarmonySigner.java"
python3 -B "$release/mobile.py" harmonyos "$temporary/unsigned"
for suffix in cer p12 p7b; do printf invalid > "$temporary/qa.$suffix"; done
if python3 -B "$release/mobile.py" harmonyos "$temporary/forged" --keystore "$temporary/qa.p12" \
    --alias qa --sha256 "$(printf '%064d' 0)" </dev/null 2>"$temporary/rejected"; then
    echo 'Invalid profile was accepted' >&2
    exit 1
fi
grep -Fq '鸿蒙应用市场发布 Profile' "$temporary/rejected"
test ! -e "$temporary/forged"
echo 'PASS SDK adapter, unsigned HAP/APP consistency and rejection of invalid profile'
