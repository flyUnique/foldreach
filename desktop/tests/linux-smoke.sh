#!/usr/bin/env bash
# Runs exclusively in the test image, on the isolated virtual X display.
set -euo pipefail
[[ -e /.dockerenv && "$DISPLAY" == ":94" && "$(id -u)" != 0 ]]
Xvfb "$DISPLAY" -screen 0 1140x860x24 -nolisten tcp > /tmp/xvfb.log 2>&1 &
xvfb=$!
trap 'kill "$xvfb" 2>/dev/null || true' EXIT
for i in $(seq 1 60); do if xdpyinfo >/dev/null 2>&1; then break; fi; sleep .1; done
openbox >/tmp/openbox.log 2>&1 &
# Docker's seccomp profile blocks nested user namespaces. These flags never ship with the app.
/app/foldreach --no-sandbox --disable-dev-shm-usage --disable-gpu > /tmp/app.log 2>&1 &
pid=$!
window=""
for i in $(seq 1 100); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    window=$(xdotool search --onlyvisible --name '^Foldreach$' 2>/dev/null | head -1 || true)
    if [[ -n "$window" ]]; then break; fi
    sleep .15
done
if [[ -z "$window" ]]; then
    echo "No desktop window"
    ps -eo pid,stat,comm | head -26
    tail -10 /tmp/app.log
    find "$HOME/.config" -name '*.dmp' -print 2>/dev/null | head -10
    exit 1
fi
sleep 1
python3 -c "from PIL import ImageGrab;ImageGrab.grab(xdisplay=':94').save('/out/linux.png')"
find "$HOME/.config" -name 'book.fr' -printf '%m %s bytes\n'
xdotool windowactivate "$window" key alt+F4
for i in $(seq 1 35); do if ! kill -0 "$pid" 2>/dev/null; then break; fi; sleep .1; done
if kill -0 "$pid" 2>/dev/null; then echo "Did not quit"; exit 1; fi
wait "$pid"
if find "$HOME/.config" -name '*.dmp' | grep -q .; then echo "Renderer diagnostics found"; exit 1; fi
echo "Linux launch and clean exit verified."
