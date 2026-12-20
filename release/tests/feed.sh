#!/usr/bin/env bash
# Build an offline, test-only feed. Never copy or retain the generated signing identity.
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 MAC_ZIP DIST_DIRECTORY" >&2; exit 2; }
release="$(cd "$(dirname "$0")/.." && pwd)"
version="$(python3 -B "$release/version.py" --print version)"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
umask 077
openssl genpkey -algorithm ED25519 -out "$temporary/test.key"
openssl pkey -in "$temporary/test.key" -pubout -out "$temporary/public.pem"
config="$temporary/config.json"
node "$release/feed.cjs" config https://updates.example.org/stable.json "$temporary/public.pem" "$config"
cp "$1" "$temporary/Foldreach-$version-macOS.zip"
node "$release/feed.cjs" sign "$config" "$temporary/site" "$temporary/Foldreach-$version-macOS.zip" \
    "$2"/windows/Foldreach-"$version"-windows-{x64,arm64}.msi \
    "$2"/linux/foldreach_"${version}"_{amd64,arm64}.deb < "$temporary/test.key"
node "$release/feed.cjs" verify "$config" "$temporary/site"
if [[ "$(uname)" == Darwin ]]; then
    xcrun swift -e '
    import CryptoKit
    import Foundation
    struct Pin: Decodable { let publicKey: Data }
    struct Envelope: Decodable { let payload: Data; let signature: Data }
    func bytes(_ i: Int) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[i])) }
    let pin = try JSONDecoder().decode(Pin.self, from: bytes(1))
    let envelope = try JSONDecoder().decode(Envelope.self, from: bytes(2))
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: pin.publicKey)
    guard key.isValidSignature(envelope.signature, for: envelope.payload),
          !key.isValidSignature(envelope.signature, for: envelope.payload + Data([0])) else { exit(1) }
    print("PASS CryptoKit verifies the exact Node Ed25519 payload and rejects tampering")
    ' "$config" "$temporary/site/stable.json"
fi
