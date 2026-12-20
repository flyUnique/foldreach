#!/usr/bin/env bash
# Used only on disposable Xvfb desktops. Never close a substitute window or
# retry a process that failed to exit. Callers still wait and check exit status.
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 && "$DISPLAY" =~ ^:[0-9]+$ ]]
name=Foldreach
if [[ "${1:-}" == --wine ]]; then name='^Foldreach$'; fi
windows="$(xdotool search --onlyvisible --name "$name")"
window="${windows%%$'\n'*}"
[[ "$window" =~ ^[0-9]+$ ]]

# Openbox can lose the first shortcut as the last viewer releases focus.
for attempt in 1 2 3; do
    if [[ "$attempt" != 1 ]]; then
        echo "Test workbench still visible after close request. Attempt $attempt."
    fi
    timeout 3 xdotool windowactivate --sync "$window"
    if [[ "$(xdotool getactivewindow)" == "$window" ]]; then
        xdotool key --delay 120 --clearmodifiers alt+F4
    fi
    for check in {1..15}; do
        if ! xdotool search --onlyvisible --name "$name" | grep -qx "$window"; then exit 0; fi
        sleep .1
    done
done
echo 'Test workbench remained visible after three requests.' >&2
exit 1
