#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
turn=""
server=""
cleanup() {
    if [[ -n "$server" ]]; then docker stop -t 1 "$server" >/dev/null || true; fi
    if [[ -n "$turn" ]]; then docker stop -t 1 "$turn" >/dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT
export HOST_TOKEN="$(openssl rand -hex 32)"
export TURN_SECRET="$(openssl rand -hex 32)"
export TURN_HOST="turn.example.org" BIND=127.0.0.1 RELAY_ONLY=1
if [[ "${FOLDREACH_ID_DIRECT:-0}" == 1 ]]; then
    export FOLDREACH_ID_TEST=1 FOLDREACH_WEB_TESTS=1 RELAY_ONLY=0
fi
export CERT_FILE="$work/server.pem" KEY_FILE="$work/server.key" FOLDREACH_TEST_CERT="$work/cert.der"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=FoldreachTestCA \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout "$KEY_FILE" -out "$work/req" 2>/dev/null
printf '%s\n' 'subjectAltName=DNS:localhost,DNS:desk.example.org,IP:127.0.0.1' 'basicConstraints=critical,CA:FALSE' \
    'keyUsage=critical,digitalSignature,keyEncipherment' 'extendedKeyUsage=serverAuth' > "$work/ext"
openssl x509 -req -in "$work/req" -days 1 -extfile "$work/ext" -CA "$work/ca.pem" \
    -CAkey "$work/ca.key" -CAcreateserial -out "$CERT_FILE"
openssl x509 -in "$work/ca.pem" -outform DER -out "$FOLDREACH_TEST_CERT"
rm "$work/ca.key"
turn="$(docker run -d --rm -p 127.0.0.1:3478:3478/udp -p 127.0.0.1:3478:3478/tcp \
    coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93 \
    -n --no-cli --no-tls --no-dtls --no-multicast-peers --realm=turn.example.org \
    --use-auth-secret --static-auth-secret="$TURN_SECRET" --log-file=stdout)"
server="$(docker run -d --rm -p 127.0.0.1:46173:46173 -e HOST_TOKEN -e TURN_SECRET -e TURN_HOST -e RELAY_ONLY \
    -e CERT_FILE=/tls/server.pem -e KEY_FILE=/tls/server.key -v "$work:/tls:ro" \
    -v "$PWD/Relay/server.py:/server.py:ro" python:3.12.13-slim python -B /server.py)"
sleep 1
docker inspect "$server" --format '{{.State.Running}}' | grep -qx true
if [[ "$RELAY_ONLY" == 1 ]]; then
    swift test --filter coordinatedTURN
fi
if [[ "${FOLDREACH_WEB_TESTS:-0}" == "1" || "${FOLDREACH_CODEC_TESTS:-0}" == "1" ]]; then
    (cd web && pnpm build)
fi
if [[ "${FOLDREACH_WEB_TESTS:-0}" == "1" ]]; then
    (cd web && node tests/interop.mjs)
fi
if [[ "${FOLDREACH_CODEC_TESTS:-0}" == "1" ]]; then
    for codec in AV1 H264 VP8; do
        (cd web && FOLDREACH_TEST_VIDEO_CODEC="$codec" node tests/interop.mjs)
    done
fi
if [[ "${FOLDREACH_MOBILE_WEB_TESTS:-0}" == "1" ]]; then
    (cd web && FOLDREACH_CLIENT=wechat node tests/interop.mjs && FOLDREACH_CLIENT=harmonyos node tests/interop.mjs)
fi
if [[ "${FOLDREACH_ANDROID_RELAY:-0}" == "1" ]]; then
    scripts/test-android-relay.sh
fi
