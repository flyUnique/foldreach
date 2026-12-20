#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --test wechat/tests/*.test.cjs
work="$PWD/.build/wechat"
mkdir -p "$work"
archive="$work/compiler-0.2.3.tgz"
expected='/MfFiXTBUwYxnrTbj1hgwk1+qGkMCTL1zi8IReOq/0SPVkUxpx19E89w+ohYCELFXkMfVbD+6ejrHh3Y1u5sVg=='
if [[ ! -f "$archive" ]]; then
    curl -fSsL --retry 2 --max-time 90 https://registry.npmjs.org/miniprogram-compiler/-/miniprogram-compiler-0.2.3.tgz -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
fi
if [[ "$(openssl dgst -sha512 -binary "$archive" | openssl base64 -A)" != "$expected" ]]; then
    echo "Unexpected WeChat compiler archive. Remove $archive and retry." >&2
    exit 1
fi
tar -C "$work" -xzf "$archive" package/bin/linux/wcc package/bin/linux/wcsc
chmod 0555 "$work"/package/bin/linux/{wcc,wcsc}
compile_template() {
    docker run --rm --network none --platform linux/amd64 --read-only --user 65534 \
        -v "$work/package/bin/linux:/tools:ro" -v "$PWD/wechat/miniprogram:/app:ro" \
        -w /app node:22-bookworm-slim "$@"
}
compile_template /tools/wcc -d -cc 0 pages/home/index.wxml pages/controller/index.wxml -gn '$gwx' > "$work/templates.js"
compile_template /tools/wcsc -db -pc 2 app.wxss pages/home/index.wxss > "$work/styles.js"
node wechat/tests/render.cjs "$work/templates.js" "$work/styles.js"
