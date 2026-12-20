#!/usr/bin/env bash
# Sign only private copies of the three actual ZIPs and verify with stock OpenSSH.
set -euo pipefail
cd "$(dirname "$0")/../.."
version="$(python3 -B release/version.py --print version)"
umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unset SSH_AUTH_SOCK SSH_ASKPASS SSH_AGENT_PID
export DELIVERY_SIGNING_KEY="$work/disposable"
export DELIVERY_PUBLIC_KEY="$DELIVERY_SIGNING_KEY.pub"
ssh-keygen -q -t ed25519 -f "$DELIVERY_SIGNING_KEY" -N '' -C 'temporary-test'
DELIVERY_KEY_FINGERPRINT="$(ssh-keygen -lf "$DELIVERY_PUBLIC_KEY" -E sha256 | awk '{print $2}')"
export DELIVERY_KEY_FINGERPRINT
python3 -B release/preflight.py --target delivery --files --strict
printf "foldreach-release %s\n" "$(cat "$DELIVERY_PUBLIC_KEY")" > "$work/trusted"
trusted=(--public-key "$DELIVERY_PUBLIC_KEY" --fingerprint "$DELIVERY_KEY_FINGERPRINT")
for path in "dist/Foldreach-$version-source.zip" "dist/self-host/Foldreach-$version-selfhost.zip" "dist/Foldreach-$version-complete.zip"; do
    name="$(basename "$path")"
    file="$work/$name"
    cp "$path" "$file"
    python3 -B release/delivery.py sign "$file" "${trusted[@]}" --signing-key "$DELIVERY_SIGNING_KEY"
    python3 -B release/delivery.py verify "$file" "${trusted[@]}"
    ssh-keygen -q -Y verify -f "$work/trusted" -I foldreach-release -n "$name@foldreach.app" -s "$file.sig" < "$file"
    printf 'changed' >> "$file"
    if python3 -B release/delivery.py verify "$file" "${trusted[@]}" >/dev/null 2>&1; then exit 1; fi
    echo "PASS detached signature, stock OpenSSH and tamper refusal: $name"
done
