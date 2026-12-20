#!/usr/bin/env bash
# A disposable Wine/Windows ARM64 desktop and Ubuntu ARM64 desktop in the same private network namespace.
set -euo pipefail
cd "$(dirname "$0")/.."
build="$PWD/.build/cross"
linux="$PWD/.build/desktop/linux-arm64/package/opt/foldreach"
windows="$PWD/.build/desktop/win32-arm64/Foldreach"
relay=0
zip=0
video=0
pages=0
kbps=""
jitter=0
wine_image="${FOLDREACH_WINE_IMAGE:-foldreach-wine-qa:arm64-12-bti}"
for option in "$@"; do
    case "$option" in
        --zip) zip=1 ;;
        --relay) relay=1 ;;
        --pages) pages=1 ;;
        --jitter) jitter=1 ;;
        --weak=*)
            [[ -z "$kbps" ]] || exit 2
            kbps="${option#*=}"
            [[ "$kbps" =~ ^[1-9][0-9]{3,4}$ && "$kbps" -le 50000 ]] || exit 2
            relay=1; pages=1 ;;
        --video=*) video="${option#*=}"; [[ "$video" =~ ^[1-9][0-9]?$ && "$video" -le 50 ]] || exit 2 ;;
        *) echo "Usage: $0 [--zip] [--pages [--relay] | --weak=KBIT [--jitter] | --relay | --video=1..50]" >&2; exit 2;;
    esac
done
[[ $video == 0 || ( $relay == 0 && $pages == 0 ) ]] || exit 2
[[ $jitter == 0 || -n "$kbps" ]] || exit 2
mkdir -p "$build/win"
(cd native
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go test -c -o "$build/qa-seat-arm64" ./cmd/input
    CGO_ENABLED=0 GOOS=windows GOARCH=arm64 go test -c -o "$build/win/input-arm64.test.exe" ./cmd/input)
# Wine needs a default interface to gather direct candidates. TURN also queries AAAA records.
bridge=(--opt com.docker.network.bridge.enable_ip_masquerade=false)
if [[ $relay == 1 ]]; then bridge+=(--internal --ipv6); fi
network="$(docker network create "${bridge[@]}" "foldreach-compat-$$")"
volume="foldreach-signals-$$"
docker volume create "$volume" >/dev/null
wine=""
work="$(mktemp -d "$build/win-stage-XXXXXX")"
server=""
turn=""
limiter=""
cleanup() {
    if [[ -n "$wine" ]]; then
        docker logs "$wine" | head -n 55 || :
        docker rm -f "$wine" >/dev/null || :
    fi
    if [[ -n "$limiter" ]]; then
        docker stop -t 3 "$limiter" >/dev/null || :
        docker logs "$limiter" 2>/dev/null | grep '^LIMIT ' || :
        docker rm "$limiter" >/dev/null || :
    fi
    if [[ -n "$server" ]]; then docker stop -t 1 "$server" >/dev/null || true; fi
    if [[ -n "$turn" ]]; then docker stop -t 1 "$turn" >/dev/null || true; fi
    docker network rm "$network" >/dev/null || :
    docker volume rm "$volume" >/dev/null || :
    rm -rf "$work"
}
trap cleanup EXIT
if [[ "$zip" == 1 ]]; then
    version="$(node -p 'require("./desktop/src/package.json").version')"
    unzip -q "dist/windows/Foldreach-$version-windows-arm64.zip" -d "$work/windows"
    windows="$work/windows/Foldreach"
    if [[ $video == 0 ]]; then
        mkdir "$work/linux"
        tar xzf "dist/linux/Foldreach-$version-linux-arm64.tar.gz" -C "$work/linux"
        linux="$work/linux/Foldreach"
    fi
fi
[[ -f "$windows/Foldreach.exe" ]]
if [[ $video -gt 0 ]]; then
    docker run --rm --init --platform linux/arm64 --network "$network" --shm-size=256m --memory=2048m --memory-swap=2048m \
        -v "$PWD/desktop/tests:/qa:ro" -v "$build/win:/tests:ro" -v "$windows:/bundle:ro" \
        -v "$PWD/scripts/qa/windows-video.cjs:/video.cjs:ro" -e "VIDEO_ROUNDS=$video" \
        "$wine_image" timeout -k 4 "$((video*50+55))" xvfb-run -s '-screen 0 1280x900x24 -nolisten tcp' -a bash /qa/wine-seat.sh
    exit 0
fi
runtime="$(cd web/node_modules/playwright-core && pwd -P)"
[[ -x "$linux/foldreach" ]]
docker run --rm --network none -v "$volume:/signals" ubuntu:24.04 chown 1000:1000 /signals
common=(--init --platform linux/arm64 --shm-size=512m -v "$PWD/desktop/tests:/qa:ro" -v "$volume:/signals")
windows_args=(--network "$network")
linux_args=(-v "$linux:/app:ro" -e FOLDREACH_QA_TRACE -e FOLDREACH_WINDOWS_FIRST)
screen=(-s '-screen 0 1280x900x24 -nolisten tcp' -a)
if [[ "$pages" == 1 ]]; then
    common+=(-e FOLDREACH_VIDEO_TEST=pages -e FOLDREACH_RESOURCE_TEST=1)
    if [[ -n "${FOLDREACH_WINDOWS_FIRST:-}" ]]; then
        screen=(-s '-screen 0 2560x1440x24 -nolisten tcp' -n 94)
        windows_args+=(-v "$build/qa-seat-arm64:/qa-seat:ro")
    else
        screen=(-s '-screen 0 1600x1000x24 -nolisten tcp' -n 95)
    fi
fi
if [[ "$relay" == 1 ]]; then
    source desktop/tests/relay-fixture.sh
    mkdir "$work/tls"
    if [[ -n "$kbps" ]]; then
        source desktop/tests/limited-turn.sh
        start_desktop_relay "$work/tls" "$network" sink.example.org
        windows_args+=(--network-alias bench.example.org)
        start_limited_turn "$network" "$kbps" "$jitter"
    else
        start_desktop_relay "$work/tls" "$network"
    fi
    common+=(-v "$work/tls/ca.pem:/test-ca.pem:ro")
    windows_args+=(-e 'NODE_EXTRA_CA_CERTS=Z:\test-ca.pem')
    linux_args+=(-e NODE_EXTRA_CA_CERTS=/test-ca.pem -e FOLDREACH_QA_TOKEN)
fi
wine="$(docker run -d "${common[@]}" "${windows_args[@]}" -v "$build/win:/tests:ro" -v "$windows:/bundle:ro" \
    "$wine_image" timeout -k 3 170 xvfb-run "${screen[@]}" bash /qa/wine-seat.sh)"
docker run --rm "${common[@]}" --network "container:$wine" "${linux_args[@]}" \
    -v "$runtime:/playwright:ro" -v "$build/qa-seat-arm64:/qa-seat:ro" foldreach-linux-qa:24.04 timeout 150 bash -euc '
    mkdir -m 700 /tmp/right
    export DISPLAY=:95
    if [[ "${FOLDREACH_VIDEO_TEST:-}" == pages && -z "${FOLDREACH_WINDOWS_FIRST:-}" ]]; then
        export DISPLAY=:94
        bash /qa/paired-scene.sh &
    fi
    HOME=/tmp/right dbus-run-session -- bash /qa/seat.sh 9482 &
    linux=$!
    ELECTRON_RUN_AS_NODE=1 /app/foldreach /qa/windows-pair.cjs
    bash /qa/close-workbench.sh
    wait "$linux"
    ! find /tmp/right -name "*.dmp" | grep -q .'
[[ "$(docker wait "$wine")" == 0 ]]
if [[ -n "$limiter" ]]; then finish_limited_turn; fi
