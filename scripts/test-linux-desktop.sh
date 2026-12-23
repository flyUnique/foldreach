#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build="$PWD/.build/cross"
mkdir -p "$build"
arch="${FOLDREACH_LINUX_ARCH:-arm64}"
case "$arch" in
    arm64) cpu=arm64;;
    x64) cpu=amd64;;
    *) exit 2;;
esac
app="$PWD/.build/desktop/linux-$arch/package/opt/foldreach"
bundle=(-v "$app:/app:ro")
command=(bash /qa/linux-pair.sh)
relay=0
managed=0
audio=0
resources=0
soak=0
benchmark=''
from_idle=0
from_click=0
repeat_pages=0
jitter=0
seed=''
delay_ms=''
following=''
change_after=''
deadline=190
for option in "$@"; do
    case "$option" in
        --relay) relay=1 ;;
        --managed) relay=1; managed=1 ;;
        --audio) audio=1 ;;
        --resources) resources=1 ;;
        --from-idle) [[ "$from_idle" == 0 ]] || exit 2; from_idle=1 ;;
        --from-click) [[ "$from_idle" == 0 ]] || exit 2; from_idle=1; from_click=1 ;;
        --repeat-pages) repeat_pages=1 ;;
        --delay-ms=*)
            [[ -z "$delay_ms" ]] || exit 2
            delay_ms="${option#*=}"
            [[ "$delay_ms" =~ ^(0|[1-9][0-9]{0,2})$ && "$delay_ms" -le 200 ]] || exit 2 ;;
        --seed=*)
            [[ -z "$seed" ]] || exit 2
            seed="${option#*=}"
            [[ "$seed" =~ ^[1-9][0-9]{0,5}$ ]] || exit 2 ;;
        --pages) [[ -z "$benchmark" ]] || exit 2; resources=1; benchmark=pages ;;
        --weak=*)
            kbps="${option#*=}"
            [[ -z "$benchmark" && "$kbps" =~ ^[1-9][0-9]{3,4}$ && "$kbps" -le 50000 ]] || exit 2
            resources=1; relay=1; benchmark=weak ;;
        --change-after=*)
            [[ -z "$change_after" ]] || exit 2
            change_after="${option#*=}"
            [[ "$change_after" =~ ^[1-9][0-9]{0,2}$ && "$change_after" -le 120 ]] || exit 2 ;;
        --then=*)
            [[ -z "$following" ]] || exit 2
            following="${option#*=}"
            [[ "$following" =~ ^[1-9][0-9]{3,4}$ && "$following" -le 50000 ]] || exit 2 ;;
        --jitter) jitter=1 ;;
        --soak) resources=1; soak=1; deadline=5400 ;;
        --deb)
            version="$(node -p 'require("./desktop/src/package.json").version')"
            file="$PWD/dist/linux/foldreach_${version}_${cpu}.deb"
            [[ -f "$file" ]]
            bundle=(--user 0:0 -v "$file:/foldreach.deb:ro")
            command=(bash -euc '
                [[ -f /.dockerenv ]]
                dpkg --install /foldreach.deb
                dpkg --verify foldreach
                [[ "$(stat -c "%u:%g:%a" /opt/foldreach/chrome-sandbox)" == "0:0:4755" ]]
                [[ -z "$(find /opt/foldreach -perm /022 -print -quit)" ]]
                [[ -f /usr/share/applications/foldreach.desktop && -f /usr/share/icons/hicolor/256x256/apps/foldreach.png ]]
                grep -Fxq "Exec=/opt/foldreach/foldreach %u" /usr/share/applications/foldreach.desktop
                grep -Fxq "MimeType=x-scheme-handler/foldreach;" /usr/share/applications/foldreach.desktop
                ln -s /opt/foldreach /app
                exec runuser -u ubuntu -- bash /qa/linux-pair.sh')
            ;;
        *) echo "Usage: $0 [--deb] [--relay|--managed] [--audio] or $0 [--deb] [--relay] (--resources|--soak|--pages [--from-idle|--from-click]|--weak=KBIT [--delay-ms=N] [--then=KBIT [--change-after=SECONDS]|--from-idle|--from-click|--repeat-pages] [--jitter [--seed=N]])" >&2; exit 2;;
    esac
done
if [[ "$resources" == 1 && ( "$managed" == 1 || "$audio" == 1 ) ]]; then
    echo "Use --resources or --soak separately from the managed and audio workflows" >&2
    exit 2
fi
if [[ -n "$change_after" && -z "$following" ]]; then
    echo "Use --change-after=1..120 with --then=KBIT" >&2
    exit 2
fi
if [[ -n "$seed" && "$jitter" == 0 ]]; then
    echo "Use --seed=1..999999 with --jitter" >&2
    exit 2
fi
if [[ "$repeat_pages" == 1 && ( "$benchmark" != weak || -n "$following" || "$from_idle" == 1 ) ]]; then
    echo "Use --repeat-pages with a fixed --weak=KBIT link and an active desktop" >&2
    exit 2
fi
if [[ "$from_idle" == 1 && ( -z "$benchmark" || -n "$following" ) ]]; then
    echo "Use --from-idle or --from-click with --pages or a fixed --weak=KBIT link" >&2
    exit 2
fi
if [[ "$soak" == 1 && -n "$benchmark" || ( "$jitter" == 1 || -n "$following" || -n "$delay_ms" ) && "$benchmark" != weak ]]; then
    echo "Use one video benchmark. --jitter, --then and --delay-ms require --weak=KBIT" >&2
    exit 2
fi
(cd native; CGO_ENABLED=0 GOOS=linux GOARCH="$cpu" go test -c -o "$build/qa-seat-$cpu" ./cmd/input)
runtime="$(cd web/node_modules/playwright-core && pwd -P)"
if [[ "${bundle[0]}" == -v ]]; then [[ -x "$app/foldreach" ]]; fi
network_args=(--opt com.docker.network.bridge.enable_ip_masquerade=false)
# A direct WebRTC peer needs a default route for local ICE gathering.
# Keep the regular non-masqueraded test network for LAN runs.
if [[ "$relay" == 1 && ( "$soak" == 1 || -n "$benchmark" ) ]]; then network_args+=(--internal); fi
network="$(docker network create "${network_args[@]}" "foldreach-qa-$$")"
work="$(mktemp -d)"
turn=""
server=""
limiter=""
cleanup() {
    if [[ -n "$limiter" ]]; then
        docker stop -t 3 "$limiter" >/dev/null || :
        # Keep numeric counters on a failed media run without masking its exit status.
        docker logs "$limiter" 2>/dev/null | grep '^LIMIT ' || :
        docker rm "$limiter" >/dev/null || :
    fi
    if [[ -n "$server" && "$managed" == 1 ]]; then
        docker logs "$server" 2>&1 | grep -E 'Error|Exception|Traceback' | cut -c 1-120 || true
    fi
    if [[ -n "$server" ]]; then docker stop -t 1 "$server" >/dev/null || true; fi
    if [[ -n "$turn" ]]; then docker stop -t 1 "$turn" >/dev/null || true; fi
    docker network rm "$network" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
extra=(--network "$network")
if [[ "$relay" == 1 ]]; then
    source desktop/tests/relay-fixture.sh
    if [[ "$benchmark" == weak ]]; then
        start_desktop_relay "$work" "$network" sink.example.org
        extra+=(--network-alias bench.example.org -e "FOLDREACH_RATE_CHANGE=$following")
        limiter="$(docker run -d --init --network "$network" --network-alias turn.example.org \
            --read-only --memory=128m --memory-swap=128m --user 1000:1000 \
            -v "$PWD/desktop/tests/turn_limit.py:/turn_limit.py:ro" -e "QA_KBPS=$kbps" -e "QA_THEN=$following" \
            -e "QA_CHANGE_AFTER=$change_after" -e "QA_JITTER=$jitter" -e "QA_SEED=${seed:-123}" -e "QA_DELAY_MS=${delay_ms:-13}" \
            python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36 \
            python -B /turn_limit.py)"
    else
        start_desktop_relay "$work" "$network"
    fi
    extra+=(-v "$work/ca.pem:/test-ca.pem:ro" -e NODE_EXTRA_CA_CERTS=/test-ca.pem -e FOLDREACH_QA_TOKEN)
fi
if [[ "$managed" == 1 ]]; then
    extra+=(-v "$work/policy:/policy" -e FOLDREACH_MANAGED_TEST=1)
fi
if [[ "$audio" == 1 ]]; then extra+=(-e FOLDREACH_AUDIO_TEST=1); fi
if [[ "$resources" == 1 ]]; then extra+=(-e FOLDREACH_RESOURCE_TEST=1 -e "FOLDREACH_VIDEO_TEST=$benchmark"); fi
if [[ "$repeat_pages" == 1 ]]; then extra+=(-e FOLDREACH_REPEAT_PAGES=1); fi
if [[ "$from_idle" == 1 ]]; then extra+=(-e FOLDREACH_FROM_IDLE=1); fi
if [[ "$from_click" == 1 ]]; then extra+=(-e FOLDREACH_FROM_CLICK=1); fi
if [[ "$soak" == 1 ]]; then extra+=(-e FOLDREACH_SOAK_TEST=1 --cpus=2.5); fi
docker run --rm --init --memory=2560m --memory-swap=2560m --platform "linux/$cpu" "${extra[@]}" --shm-size=512m "${bundle[@]}" \
    -v "$PWD/desktop/tests:/qa:ro" -v "$runtime:/playwright:ro" -v "$build/qa-seat-$cpu:/qa-seat:ro" \
    "${FOLDREACH_LINUX_QA_IMAGE:-foldreach-linux-qa:24.04}" timeout "$deadline" "${command[@]}"
if [[ -n "$limiter" ]]; then
    docker stop -t 3 "$limiter" >/dev/null
    docker logs "$limiter" | grep '^LIMIT '
    [[ "$(docker wait "$limiter")" == 0 ]]
    docker rm "$limiter" >/dev/null
    limiter=""
fi
if [[ "$managed" == 1 ]]; then wait "$policy_test"; fi
