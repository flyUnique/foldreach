#!/usr/bin/env bash
set -euo pipefail
[[ -f /.dockerenv && "$DISPLAY" =~ ^:9[45]$ && "$(id -u)" != 0 ]]
export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache" XDG_SESSION_TYPE=x11
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME"
if [[ "${FOLDREACH_AUDIO_TEST:-0}" == 1 ]]; then
    export XDG_RUNTIME_DIR="$HOME/run"
    mkdir -m 700 "$XDG_RUNTIME_DIR"
    pulseaudio -n -L module-native-protocol-unix -L 'module-null-sink sink_name=synthetic' \
        --daemonize=yes --exit-idle-time=-1
    [[ "$(pactl get-default-sink)" == synthetic ]]
fi
geometry=1140x860
if [[ "${FOLDREACH_RESOURCE_TEST:-0}" == 1 ]]; then
    if [[ "$DISPLAY" == :94 ]]; then geometry=2560x1440; else geometry=1600x1000; fi
fi
# A synthetic scene does not generate local input. Keep the private Xvfb
# display from blanking in the middle of a long resource test.
Xvfb "$DISPLAY" -screen 0 "${geometry}x24" -s 0 -nolisten tcp -noreset > "$HOME/x.log" 2>&1 &
for i in $(seq 1 50); do if xdpyinfo >/dev/null 2>&1; then break; fi; sleep .1; done
[[ -S "/tmp/.X11-unix/X${DISPLAY#:}" ]] || { echo 'Missing X11 socket'; exit 1; }
openbox > "$HOME/openbox.log" 2>&1 &
for i in $(seq 1 50); do
    if xprop -root _NET_SUPPORTING_WM_CHECK | grep -q 'window id'; then break; fi
    sleep .1
done
xprop -root _NET_SUPPORTING_WM_CHECK | grep -q 'window id'
FOLDREACH_TEST_SEAT=1 /qa-seat -test.run '^TestSyntheticSeat$' -test.timeout=96m -test.v > "$HOME/seat.log" 2>&1 &
for i in $(seq 1 40); do if grep -q 'Synthetic seat ready' "$HOME/seat.log"; then break; fi; sleep .1; done
grep 'Synthetic seat ready' "$HOME/seat.log" || { tail -5 "$HOME/seat.log"; exit 1; }
while true; do
    /app/foldreach --no-sandbox --disable-gpu --disable-dev-shm-usage --remote-debugging-port="$1" \
        --remote-debugging-address=127.0.0.1 --user-data-dir="$HOME/profile" >> "$HOME/runtime.log" 2>&1 &
    pid=$!
    echo "$pid" > "$HOME/app.pid.next"
    mv "$HOME/app.pid.next" "$HOME/app.pid"
    result=0
    wait "$pid" || result=$?
    if [[ ! -f "$HOME/restart" ]]; then exit "$result"; fi
    [[ "$(cat "$HOME/restart")" == "$pid" && ( "$result" == 0 || "$result" == 143 ) ]]
    rm "$HOME/restart"
done
