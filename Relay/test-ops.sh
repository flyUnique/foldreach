#!/bin/bash
# All containers share a temporary, networkless loopback namespace, never the host network.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
work="$(mktemp -d)"
keeper=""
proxy=""
gateway=""
python_image="python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36"
nginx_image="nginx:1.28.0-alpine@sha256:30f1c0d78e0ad60901648be663a710bdadf19e4c10ac6782c235200619158284"
manage() { python3 -B -W error "$work/package/Relay/ops.py" "$@"; }
cleanup() {
    if [[ -n "$gateway" ]]; then gateway_compose down --timeout 2 >/dev/null 2>&1 || :; fi
    if [[ -n "$proxy" ]]; then docker rm -f "$proxy" >/dev/null 2>&1 || :; fi
    for role in center recovered east west; do
        if [[ -f "$work/$role/config.json" ]]; then manage stop "$work/$role" >/dev/null 2>&1 || :; fi
    done
    if [[ -n "$keeper" ]]; then docker rm -f "$keeper" >/dev/null 2>&1 || :; fi
    rm -rf "$work"
}
trap cleanup EXIT
if [[ -n "${FOLDREACH_TEST_PACKAGE:-}" ]]; then
    [[ -d "$FOLDREACH_TEST_PACKAGE/Relay" && -d "$FOLDREACH_TEST_PACKAGE/runtime" ]]
    mkdir "$work/package"
    cp -R "$FOLDREACH_TEST_PACKAGE/Relay" "$FOLDREACH_TEST_PACKAGE/runtime" "$work/package/"
    python3 -B "$work/package/Relay/bundle.py" --check
    python3 -B "$work/package/Relay/images.py" check
    python_image="$(python3 -B "$work/package/Relay/images.py" gateway)"
    export FOLDREACH_OFFLINE=1
else
    python3 -B bundle.py --output "$work/package/Relay"
fi
python3 -B "$work/package/Relay/bundle.py" --check
keeper="$(docker run --rm --pull=never -d --network=none --read-only --cap-drop=ALL \
    --add-host east.example.org:127.0.0.1 --add-host west.example.org:127.0.0.2 \
    --add-host desk.example.org:127.0.0.1 --add-host admin.example.org:127.0.0.1 --add-host control.example.org:127.0.0.1 \
    "$python_image" python -B -c 'import signal; signal.pause()')"
test "$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$keeper")" = none
python3 -B - "$work" "$keeper" <<'PY'
import json, sys
from pathlib import Path
work = Path(sys.argv[1])
for name in ("center", "east", "west"):
    template = "center" if name == "center" else "turn"
    settings = json.loads((work / "package/Relay/deploy" / (template + ".example.json")).read_text())
    settings.update(NETWORK="container:" + sys.argv[2], BIND="127.0.0.2" if name == "west" else "127.0.0.1")
    if name == "center":
        settings.update(ADMIN_ORIGIN="https://admin.example.org:9443", TURN_PROBE_INTERVAL=1)
    else:
        settings.update(TURN_HOST=name + ".example.org", PUBLIC_IP=settings["BIND"])
    (work / (name + ".json")).write_text(json.dumps(settings))
PY
manage init "$work/center" "$work/center.json"
for node in east west; do
    manage init "$work/$node" "$work/$node.json" --turn-secret-file "$work/center/keys/turn-secret"
done
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=FoldreachTest \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
for purpose in server client; do
    openssl req -new -newkey rsa:2048 -nodes -subj "/CN=$purpose" -keyout "$work/$purpose.key" -out "$work/$purpose.req" 2>/dev/null
    printf '%s\n' 'subjectAltName=DNS:desk.example.org,DNS:admin.example.org,DNS:control.example.org' 'basicConstraints=critical,CA:FALSE' \
        'keyUsage=critical,digitalSignature,keyEncipherment' "extendedKeyUsage=${purpose}Auth" > "$work/ext"
    openssl x509 -req -in "$work/$purpose.req" -days 1 -extfile "$work/ext" -CA "$work/ca.crt" \
        -CAkey "$work/ca.key" -CAcreateserial -out "$work/$purpose.crt" 2>/dev/null
done
# All fixtures have matching key pairs. Only the SAN, lifetime or usage should cause rejection.
printf '%s\n' 'subjectAltName=DNS:other.example.org' 'extendedKeyUsage=serverAuth' > "$work/wrong.ext"
openssl x509 -req -in "$work/server.req" -days 1 -extfile "$work/wrong.ext" -CA "$work/ca.crt" \
    -CAkey "$work/ca.key" -CAcreateserial -out "$work/mismatch.crt" 2>/dev/null
if openssl x509 -help 2>&1 | grep -e '-not_after' >/dev/null; then
    printf '%s\n' 'subjectAltName=DNS:desk.example.org' 'extendedKeyUsage=serverAuth' > "$work/expired.ext"
    openssl x509 -req -in "$work/server.req" -not_before 20000101000000Z -not_after 20010101000000Z \
        -extfile "$work/expired.ext" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
        -out "$work/expired.crt" 2>/dev/null
fi
rm "$work/ca.key"
cp "$work/server.crt" "$work/center/tls/fullchain.pem"
cp "$work/server.key" "$work/center/tls/privkey.pem"
chmod 600 "$work/center/tls/"*
FOLDREACH_CENTER_HOME="$work/center" FOLDREACH_TURN_HOME="$work/east" \
    python3 -B ../release/preflight.py --target center --target turn --files --strict
reject_tls() {
    local cert="$1" operation="$2"
    cp "$work/$cert.crt" "$work/center/tls/fullchain.pem"
    if [[ "$cert" == client ]]; then cp "$work/client.key" "$work/center/tls/privkey.pem"; fi
    if manage "$operation" "$work/center" >"$work/denied" 2>&1; then
        echo "Unexpected success for $cert certificate during $operation" >&2
        exit 1
    fi
    grep -q 'TLS' "$work/denied"
    cp "$work/server.crt" "$work/center/tls/fullchain.pem"
    cp "$work/server.key" "$work/center/tls/privkey.pem"
    echo "PASS $operation refused $cert certificate before service changes"
}
reject_tls mismatch validate
reject_tls client validate
if [[ -s "$work/expired.crt" ]]; then reject_tls expired validate; fi
for role in east west center; do
    manage validate "$work/$role"
    manage deploy "$work/$role"
    manage check "$work/$role"
done
python3 -B - "$work" "$keeper" <<'PY'
import hashlib, json, subprocess, sys
from pathlib import Path
work = Path(sys.argv[1]).resolve()
keys = [file.read_bytes().strip() for file in (work / "center/keys").iterdir()]
for role in ("east", "west", "center"):
    name = "foldreach-" + hashlib.sha256(str(work / role).encode()).hexdigest()[:16]
    ids = subprocess.check_output(["docker", "ps", "-q", "--filter", "label=com.docker.compose.project=" + name]).split()
    assert len(ids) == (2 if role == "center" else 1)
    if role == "center":
        (work / "test-project").write_text(name)
    for container in ids:
        raw = subprocess.check_output(["docker", "inspect", container])
        logs = subprocess.check_output(["docker", "logs", container], stderr=subprocess.STDOUT)
        assert not any(key in raw + logs for key in keys)
        info = json.loads(raw)[0]
        assert info["HostConfig"]["NetworkMode"] == "container:" + sys.argv[2]
        if role != "center":
            targets = {mount["Destination"] for mount in info["Mounts"]}
            assert "/run/turn-secret" in targets and not targets.intersection({"/keys", "/tls", "/state"})
print("PASS isolated network and separate mounts, credentials absent from metadata and startup output.")
PY
if [[ -n "${FOLDREACH_TEST_PACKAGE:-}" ]]; then
    # Exercise the same Compose files delivered to operators, in the networkless test namespace.
    cp "$work/client.crt" "$work/other.crt"
    chmod 644 "$work/ca.crt" "$work/other.crt"
    export GATEWAY_MESH=desk.example.org TURN_HOST=desk.example.org GATEWAY_ORIGIN=https://control.example.org:9444
    export FOLDREACH_PYTHON_IMAGE="$python_image" GATEWAY_CA_FILE="$work/other.crt"
    GATEWAY_ARCH="$(docker version --format '{{.Server.Arch}}')"
    export GATEWAY_ARCH
    printf '%s\n' 'services:' '  gateway:' "    network_mode: container:$keeper" '    restart: "no"' > "$work/qa.yaml"
    gateway_compose() {
        docker compose --env-file /dev/null -p "$gateway" -f "$FOLDREACH_TEST_PACKAGE/Relay/compose.gateway.yaml" \
            -f "$FOLDREACH_TEST_PACKAGE/Relay/deploy/compose.gateway-ca.yaml" -f "$work/qa.yaml" "$@"
    }
    start_gateway() {
        python3 -B "$FOLDREACH_TEST_PACKAGE/release/preflight.py" --target gateway --files --strict
        gateway_compose config --format json | python3 -B -c '
import json, sys
services = json.load(sys.stdin)["services"]
assert set(services) == {"gateway"} and services["gateway"]["network_mode"] == "container:" + sys.argv[1]
assert all(v["read_only"] for v in services["gateway"]["volumes"])' "$keeper"
        gateway_compose up -d --pull never --force-recreate
    }
    gateway="foldreach-web-qa-$$"
    start_gateway
fi
proxy="$(docker run -d --rm --pull=never --network="container:$keeper" \
    -v "$work/package/Relay/deploy/gateway.nginx.conf:/etc/nginx/conf.d/gateway.conf:ro" \
    -v "$work/package/Relay/deploy/admin.nginx.conf:/etc/nginx/conf.d/default.conf:ro" \
    -v "$work/server.crt:/etc/foldreach/tls/fullchain.pem:ro" -v "$work/server.key:/etc/foldreach/tls/privkey.pem:ro" \
    -v "$work/ca.crt:/etc/foldreach/tls/operators.pem:ro" --entrypoint nginx "$nginx_image" -g 'daemon off;')"
exercise() {
    docker run --rm --pull=never --read-only --network="container:$keeper" \
        -v "$work:/test:ro" -v "$PWD/qa/ops_fixture.py:/qa.py:ro" "$python_image" python -B -W error /qa.py "$1" "${gateway:+gateway}"
}
if [[ -n "$gateway" ]]; then
    exercise badca
    export GATEWAY_CA_FILE="$work/ca.crt"
    start_gateway
fi
exercise both
center_project="$(cat "$work/test-project")"
running_center() { docker ps --filter "label=com.docker.compose.project=$center_project" --format '{{.ID}}' | sort; }
before="$(running_center)"
[[ -n "$before" ]]
reject_tls mismatch deploy
[[ "$before" == "$(running_center)" ]]
manage check "$work/center"
manage switch "$work/center"
manage stop "$work/west"
exercise degraded
manage deploy "$work/west"
exercise both
manage backup "$work/center" "$work/archive.sqlite3"
manage verify "$work/archive.sqlite3"
manage stop "$work/center"
manage init "$work/recovered" "$work/center.json"
cp "$work/center/keys/"{host-token,turn-secret} "$work/recovered/keys/"
cp "$work/center/tls/"* "$work/recovered/tls/"
manage restore "$work/recovered" "$work/archive.sqlite3"
manage deploy "$work/recovered"
exercise recovered
python3 -B "$work/package/Relay/bundle.py" --check
echo "PASS isolated deployment, nginx, failover, TURN outage, online backup, quarantine and review."
