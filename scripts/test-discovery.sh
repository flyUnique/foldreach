#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${FOLDREACH_LINUX_ARCH:-arm64}"
image="${FOLDREACH_LINUX_QA_IMAGE:-foldreach-linux-qa:24.04}"
app="$PWD/.build/desktop/linux-$arch/package/opt/foldreach"
[[ -x "$app/foldreach" ]]
network="$(docker network create --opt com.docker.network.bridge.enable_ip_masquerade=false "fr-local-$$")"
server=""
cleanup() {
    if [[ -n "$server" ]]; then docker stop -t 1 "$server" >/dev/null || true; fi
    docker network rm "$network" >/dev/null || true
}
trap cleanup EXIT
options=(--network "$network" -e ELECTRON_RUN_AS_NODE=1 -v "$app:/app:ro" -v "$PWD/desktop/src:/source:ro"
    -v "$PWD/desktop/tests:/qa:ro" "$image" /app/foldreach /qa/discovery.cjs)
server="$(docker run --rm -d "${options[@]}" advertise)"
for i in {1..25}; do if docker logs "$server" 2>&1 | grep -q 'ready'; then break; fi; sleep .1; done
docker run --rm "${options[@]}" browse
