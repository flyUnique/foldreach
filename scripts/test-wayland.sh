#!/usr/bin/env bash
# Only the isolated compositor gets the test portal chooser. No host sockets are mounted.
set -euo pipefail
cd "$(dirname "$0")/.."
build="$PWD/.build/cross"
mkdir -p "$build"
(cd native; CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go test -c -o "$build/qa-portal-arm64" ./cmd/input)
runtime="$(cd web/node_modules/playwright-core && pwd -P)"
app="$PWD/.build/desktop/linux-arm64/package/opt/foldreach"
bundle=(-v "$app:/app:ro")
launch='exec bash /qa/portal.sh'
case "${1-}" in
    '') [[ -x "$app/foldreach" ]] ;;
    --deb)
        file="$PWD/dist/linux/foldreach_$(node -p 'require("./desktop/src/package.json").version')_arm64.deb"
        [[ -f "$file" ]]
        bundle=(--user 0:0 -v "$file:/foldreach.deb:ro")
        launch='dpkg -i /foldreach.deb; ln -s /opt/foldreach /app; exec runuser -u ubuntu -- bash /qa/portal.sh' ;;
    *) exit 2 ;;
esac
network="$(docker network create --opt com.docker.network.bridge.enable_ip_masquerade=false "foldreach-portal-$$")"
trap 'docker network rm "$network" >/dev/null' EXIT
docker run --rm --init --platform linux/arm64 --network "$network" --shm-size=512m "${bundle[@]}" \
    -v "$PWD/desktop/tests:/qa:ro" -v "$runtime:/playwright:ro" -v "$build/qa-portal-arm64:/qa-seat:ro" \
    foldreach-linux-qa:portal timeout 145 bash -euc "$launch"
