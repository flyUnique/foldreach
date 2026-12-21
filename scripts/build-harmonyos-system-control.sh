#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
module="harmonyos/entry/src/main/module.json5"
variant="harmonyos/entry/src/main/module.system.json5"
backup="$(mktemp)"
cp "$module" "$backup"
restore() {
    cp "$backup" "$module"
    rm -f "$backup"
}
trap restore EXIT
cp "$variant" "$module"
./scripts/build-harmonyos.sh "$@"
