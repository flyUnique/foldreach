#!/usr/bin/env bash
# Run shared checks without touching an installed app, a personal browser profile or a real desktop.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ($# -eq 1 && "$1" != --interop) ]]; then
    echo "Usage: $0 [--interop]" >&2
    exit 2
fi

(cd web && pnpm check && pnpm test && pnpm build && pnpm test:browser)
node --test desktop/tests/*.test.cjs
python3 -B -W error -m unittest discover -s desktop/tests
if command -v pwsh >/dev/null; then
    pwsh -NoProfile -File desktop/tests/windows-report.ps1
    pwsh -NoProfile -File desktop/tests/windows-lifecycle.ps1
fi
python3 -B -W error -m unittest discover -s Relay
(
    cd native
    go mod verify
    go test -count=1 -race ./...
    go vet ./...
    for system in windows linux; do
        for arch in amd64 arm64; do
            CGO_ENABLED=0 GOOS="$system" GOARCH="$arch" go vet ./...
            echo "PASS go vet $system/$arch"
        done
    done
)

if [[ "${1:-}" == --interop ]]; then
    # Requires macOS, the packaged gateway and HarmonyOS HAP, plus Docker for WXML/WXSS.
    scripts/test-wechat.sh
    python3 -B -W error scripts/test-gateway.py
    (
        cd web
        for client in browser wechat harmonyos; do
            FOLDREACH_CLIENT="$client" node tests/interop.mjs
        done
    )
else
    node --test wechat/tests/*.test.cjs
fi
