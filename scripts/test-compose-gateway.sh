#!/usr/bin/env bash
# Test the deployment file using a private loopback. No host listeners or existing services.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${FOLDREACH_TEST_PACKAGE:-}" ]]; then
    cd "$FOLDREACH_TEST_PACKAGE"
    python3 -B Relay/bundle.py --check
    FOLDREACH_PYTHON_IMAGE="$(python3 -B Relay/images.py gateway)"
    export FOLDREACH_PYTHON_IMAGE
fi
work="$(mktemp -d)"
project="foldreach-web-qa-$$"
# A new isolated Compose project never reads a working deployment's .env file.
export HOST_TOKEN=fixture-only TURN_SECRET=fixture-only TURN_HOST=desk.example.org PUBLIC_IP=192.0.2.10
export GATEWAY_ORIGIN=https://control.example.org GATEWAY_MESH=desk.example.org
case "$(docker info --format '{{.Architecture}}')" in
    arm64|aarch64) export GATEWAY_ARCH=arm64;;
    amd64|x86_64) export GATEWAY_ARCH=amd64;;
    *) echo 'Expected an ARM64 or x64 Docker host' >&2; exit 2;;
esac
test -x "dist/gateway/foldreach-gateway-linux-$GATEWAY_ARCH"
touch "$work/empty"
printf '%s\n' 'services:' '  gateway:' '    network_mode: none' '    restart: "no"' > "$work/qa.yaml"
config=(docker compose --env-file "$work/empty" -p "$project" -f Relay/compose.yaml -f Relay/compose.gateway.yaml)
if [[ -n "${FOLDREACH_TEST_PACKAGE:-}" ]]; then
    # The managed deployment uses the standalone gateway file, independently of the legacy coordinator.
    config=(docker compose --env-file /dev/null -p "$project" -f Relay/compose.gateway.yaml)
fi
qa=("${config[@]}" -f "$work/qa.yaml")
cleanup() {
    "${qa[@]}" down --timeout 2 >/dev/null 2>&1 || :
    rm -rf "$work"
}
trap cleanup EXIT
"${config[@]}" config --quiet
"${qa[@]}" up -d --pull never --no-deps gateway
container="$("${qa[@]}" ps -q gateway)"
test "$(docker inspect "$container" --format '{{.HostConfig.NetworkMode}}')" = none
"${qa[@]}" exec -T gateway python -B - <<'PY'
import http.client
import os
import ssl
import time

assert os.geteuid() == 65534
assert 'HOST_TOKEN' not in os.environ and 'TURN_SECRET' not in os.environ
assert ssl.create_default_context().cert_store_stats()['x509_ca'] > 0

def get(path, status, host='control.example.org'):
    client = http.client.HTTPConnection('127.0.0.1', 8787, timeout=2)
    try:
        client.request('GET', path, headers={'Host': host, 'Origin': 'https://control.example.org'})
        response = client.getresponse()
        assert response.status == status, (path, response.status)
        return response.read()
    finally:
        client.close()

for attempt in range(20):
    try:
        assert b'Foldreach' in get('/', 200)
        break
    except ConnectionRefusedError:
        if attempt == 19:
            raise
        time.sleep(.15)
assert get('/?client=wechat', 200) == get('/', 200)
assert len(get('/app.js', 200)) > 1000
get('/', 403, 'wrong.example.org')
get('/signal/lan/192.168.1.5', 403)
get('/signal/mesh/unknown.example.org', 403)
get('/signal/mesh/desk.example.org', 426)
print('PASS loopback gateway, packaged web client, WeChat route, isolated credentials and exact coordinator.')
PY
