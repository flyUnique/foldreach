#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
(cd web && pnpm build)
mkdir -p dist/gateway
cp web/build/{app.js,app.css,icon.png,index.html,NOTICE.txt} native/cmd/gateway/site/
cp "$root"/{LICENSE,NOTICE} native/cmd/gateway/site/
cp web/build/NOTICE.txt dist/gateway/CLIENT-NOTICE.txt
cp "$root"/{LICENSE,NOTICE} dist/gateway/
python3 -B scripts/portable.py web/build dist/gateway/Foldreach-web.zip app.js app.css icon.png index.html NOTICE.txt LICENSE NOTICE
cd native
go test ./internal/gateway
install -m 0644 "$(go list -m -f '{{.Dir}}' github.com/coder/websocket)/LICENSE.txt" "$root/dist/gateway/WEBSOCKET-LICENSE.txt"
goroot="$(go env GOROOT)"
if [[ ! -f "$goroot/LICENSE" ]]; then goroot="$(dirname "$goroot")"; fi
install -m 0644 "$goroot/LICENSE" "$root/dist/gateway/GO-LICENSE.txt"
for target in "${@:-darwin-arm64}"; do
    prefix="${target%-*}"
    cpu="${target#*-}"
    extension=""
    if [[ "$prefix" == "windows" ]]; then extension=".exe"; fi
    CGO_ENABLED=0 GOOS="$prefix" GOARCH="$cpu" go build -buildvcs=false -trimpath -ldflags="-s -w" \
        -o "$root/dist/gateway/foldreach-gateway-$target$extension" ./cmd/gateway
done
