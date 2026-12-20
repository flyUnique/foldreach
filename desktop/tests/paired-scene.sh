#!/usr/bin/env bash
# A private container volume carries commands and numeric submission times.
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 && "$DISPLAY" == :94 ]]
[[ "$FOLDREACH_RESOURCE_TEST" == 1 && "$FOLDREACH_VIDEO_TEST" == pages ]]
await_stage() {
    for i in $(seq 1 1500); do
        if [[ -e "/signals/$1" ]]; then return 0; fi
        sleep .05
    done
    return 1
}
await_stage start-scene
{
    echo fast
    await_stage start-pages
    echo pages
    await_stage end-scene
} | /qa-seat -test.run '^TestSyntheticScene$' -test.timeout=70s >/signals/scene
grep -qx PASS /signals/scene
touch /signals/scene-closed
