#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
export DEVECO_STUDIO_HOME="${DEVECO_STUDIO_HOME:-/Applications/DevEco-Studio.app/Contents}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$DEVECO_STUDIO_HOME/sdk}"
(cd web && pnpm check && pnpm build)
resources="harmonyos/entry/src/main/resources"
mkdir -p "$resources/rawfile/client" "$resources/base/media" harmonyos/AppScope/resources/base/media dist/harmonyos
for scope in "$resources" harmonyos/AppScope/resources; do
    cp Apps/Assets.xcassets/AppIcon.appiconset/ios-1024.png "$scope/base/media/app_icon.png"
done
cp web/build/{app.js,app.css,icon.png,index.html,NOTICE.txt} "$resources/rawfile/client/"
cp "$root"/{LICENSE,NOTICE} "$resources/rawfile/"
export PATH="$DEVECO_STUDIO_HOME/tools/hvigor/bin:$DEVECO_STUDIO_HOME/tools/ohpm/bin:$DEVECO_STUDIO_HOME/tools/node/bin:$PATH"
cd harmonyos
ohpm install
(cd entry && ohpm install)
for mode in debug release; do
    hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode="$mode" --no-daemon
done
hvigorw assembleApp --mode project -p product=default -p buildMode=release --no-daemon
out="$root/dist/harmonyos/Foldreach-0.5.2-unsigned.hap"
cp entry/build/default/outputs/default/entry-default-unsigned.hap "$out"
unzip -tq "$out"
for file in app.js app.css icon.png index.html NOTICE.txt; do
    unzip -p "$out" "resources/rawfile/client/$file" | cmp - "$root/web/build/$file"
done
for file in LICENSE NOTICE; do
    unzip -p "$out" "resources/rawfile/$file" | cmp - "$root/$file"
done
