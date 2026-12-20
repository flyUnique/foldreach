#!/usr/bin/env bash
# A disposable, self-signed certificate, never a distribution identity.
set -euo pipefail
release="$(cd "$(dirname "$0")/.." && pwd)"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
umask 077
tool="${JAVA_HOME:?Use JDK 21}/bin/keytool"
key="$temporary/test.p12"
password="$(openssl rand -hex 32)"
printf '%s\n%s\n' "$password" "$password" | "$tool" -genkeypair -alias qa -keystore "$key" \
    -keyalg RSA -keysize 2048 -validity 365 -dname 'CN=Disposable QA' -storetype PKCS12 2>/dev/null
pin="$(printf '%s\n' "$password" | "$tool" -exportcert -alias qa -keystore "$key" 2>/dev/null | shasum -a 256 | awk '{print $1}')"
sign() {
    printf '%s\n' "$password" | python3 -B "$release/mobile.py" android "$temporary/output" \
        --keystore "$key" --alias qa --sha256 "$1"
}
if sign "$(printf '%064d' 0)" 2>/dev/null; then
    echo 'Wrong certificate was accepted' >&2
    exit 1
fi
test ! -e "$temporary/output"
sign "$pin"
test "$(find "$temporary/output" -type f | wc -l)" -eq 2
echo 'PASS Android test key, pinned signer, APK and AAB verification'
