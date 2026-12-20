#!/usr/bin/env bash
set -euo pipefail
[[ -f /.dockerenv && "$HOME" == /tmp/left && "${WLR_BACKENDS-}" == headless ]]
read -r output
[[ "$output" == *HEADLESS-1 ]]
touch /tmp/left/choosing
for _ in {1..120}; do
    if [[ -f /tmp/left/decision ]]; then
        answer="$(cat /tmp/left/decision)"
        rm -f /tmp/left/decision /tmp/left/choosing
        [[ "$answer" == accept ]] || exit 1
        printf '%s\n' "$output"
        exit 0
    fi
    sleep .1
done
exit 1
