#!/usr/bin/env bash
# A throwaway, offline CA. Never install it into a trust store.
set -euo pipefail
[[ -f /.dockerenv && $# == 1 ]] || exit 2
release="$(cd "$(dirname "$0")/.." && pwd)"
windows="$(cd "$1" && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf -- "$temp"' EXIT
umask 077
cd "$temp"
password="$(openssl rand -hex 32)"
openssl req -new -x509 -nodes -newkey rsa:2048 -keyout ca.key -out ca.pem -days 1 \
    -subj '/CN=Foldreach QA signing test root' 2>/dev/null
openssl req -new -nodes -newkey rsa:2048 -keyout qa.key -out qa.csr -subj '/CN=Foldreach QA' 2>/dev/null
printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'extendedKeyUsage=codeSigning' 'keyUsage=digitalSignature' > extensions
openssl x509 -req -days 1 -in qa.csr -CA ca.pem -CAkey ca.key -CAcreateserial -extfile extensions -out qa.pem
printf '%s\n' "$password" | openssl pkcs12 -export -inkey qa.key -in qa.pem -out qa.pfx -passout stdin
pin="$(openssl x509 -in qa.pem -outform DER | sha256sum | awk '{print $1}')"
args=(--ca-file ca.pem --sha256 "$pin")
printf '%s\n' "$password" | python3 -B "$release/windows.py" "$windows" signed --pfx qa.pfx "${args[@]}"
python3 -B "$release/windows.py" signed signed --verify-only "${args[@]}"
for package in signed/*.msi; do
    if osslsigncode verify -CAfile ca.pem -require-leaf-hash "sha256:$(printf '%064d' 0)" -in "$package" >/dev/null; then
        echo 'Accepted an unexpected signing key' >&2
        exit 1
    fi
done
echo 'PASS both MSI and executable Authenticode signatures and wrong-pin rejection'
