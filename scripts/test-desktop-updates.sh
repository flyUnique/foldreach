#!/usr/bin/env bash
# Run a real installed desktop and the update origin in the same networkless test container.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${FOLDREACH_LINUX_ARCH:-arm64}"
case "$arch" in arm64) cpu=arm64;; x64) cpu=amd64;; *) exit 2;; esac
version="$(python3 -B release/version.py --print version)"
package="$PWD/dist/linux/foldreach_${version}_${cpu}.deb"
runtime="$(cd web/node_modules/playwright-core && pwd -P)"
[[ -f "$package" ]]
docker run --rm --init --network none --pull never --platform "linux/$cpu" --shm-size=256m --user 0:0 \
    -v "$package:/current.deb:ro" -v "$runtime:/playwright:ro" -v "$PWD/release:/release:ro" \
    "${FOLDREACH_LINUX_QA_IMAGE:-foldreach-linux-qa:24.04}" timeout 160 bash -euc '
    [[ -f /.dockerenv ]]
    dpkg -i /current.deb
    dpkg --verify foldreach
    app=/opt/foldreach/resources/app
    # Only in the disposable test container: use an older version floor and a local pin.
    # Both the main process and shipped renderer remain byte-for-byte the installed code.
    cd "$app"
    python3 -B - <<"PY"
from pathlib import Path
import json
metadata = Path("package.json")
data = json.loads(metadata.read_bytes())
assert data["build"] > 1 and json.loads(Path("update-config.json").read_bytes()) == {}
data.update(version="0.0.1", build=1)
metadata.write_text(json.dumps(data))
PY
    chown ubuntu:ubuntu update-config.json
    cd /home/ubuntu
    exec runuser -u ubuntu -- env ELECTRON_RUN_AS_NODE=1 /opt/foldreach/foldreach /release/tests/desktop-updates.cjs'
