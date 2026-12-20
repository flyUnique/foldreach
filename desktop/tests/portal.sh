#!/usr/bin/env bash
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 ]]
report() {
    ps -eo pid,stat,comm | grep -E 'foldreach|Xvfb|qa-seat|sway|portal|pipewire|wireplumber' | head -30 || true
    for file in /tmp/left/*.log /tmp/right/runtime.log; do
        [[ -f "$file" ]] || continue
        echo "${file##*/}"
        grep -Ei 'fatal|error|failed|uncaught|crash|signal|not found|screen|portal|warning|invalid' "$file" | cut -c1-150 | tail -5 || true
    done
    grep -Ei 'output|format|frame|renderer|error' /tmp/left/sway.log | tail -14 || true
    tail -18 /tmp/left/wlr.log || true
    find /tmp/left /tmp/right -name '*.dmp' -print | head -3
}
trap report ERR
if [[ "${1:-}" == host ]]; then
    export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
    export XDG_CONFIG_HOME="$HOME/.config" XDG_CACHE_HOME="$HOME/.cache" XDG_RUNTIME_DIR="$HOME/runtime"
    export XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=sway WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman
    unset DISPLAY
    mkdir -m 700 "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_RUNTIME_DIR"
    printf 'xwayland disable\noutput HEADLESS-1 enable mode 1200x800 bg #203560 solid_color\nfont monospace 10\n' > "$HOME/sway.conf"
    sway -d -c "$HOME/sway.conf" >"$HOME/sway.log" 2>&1 &
    for _ in {1..60}; do
        socket="$(find "$XDG_RUNTIME_DIR" -type s -name 'wayland-*' | head -1)"
        [[ -z "$socket" ]] || break
        sleep .1
    done
    [[ -S "$socket" ]]
    export WAYLAND_DISPLAY="${socket##*/}"
    export SWAYSOCK="$(find "$XDG_RUNTIME_DIR" -name 'sway-ipc*.sock' -type s | head -1)"
    swaymsg -r -t get_outputs | python3 -c 'import sys,json; print([(o["name"],o["active"],o["rect"]) for o in json.load(sys.stdin)])'
    dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_SESSION_TYPE HOME WLR_BACKENDS
    mkdir -p "$XDG_CONFIG_HOME/xdg-desktop-portal-wlr"
    printf '[screencast]\nchooser_type=dmenu\nchooser_cmd=bash /qa/synthetic-picker.sh\n' > "$XDG_CONFIG_HOME/xdg-desktop-portal-wlr/config"
    pipewire > "$HOME/pipewire.log" 2>&1 &
    for _ in {1..60}; do [[ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ]] || break; sleep .1; done
    [[ -S "$XDG_RUNTIME_DIR/pipewire-0" ]]
    wireplumber > "$HOME/wireplumber.log" 2>&1 &
    /usr/libexec/xdg-desktop-portal-wlr -l DEBUG >"$HOME/wlr.log" 2>&1 &
    for _ in {1..30}; do
        if dbus-send --session --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.NameHasOwner \
            string:org.freedesktop.impl.portal.desktop.wlr | grep -q "boolean true"; then break; fi
        sleep .1
    done
    /usr/libexec/xdg-desktop-portal >"$HOME/portal.log" 2>&1 &
    FOLDREACH_TEST_SEAT=1 /qa-seat -test.run '^TestSyntheticSeat$' -test.v > "$HOME/seat.log" 2>&1 &
    for _ in {1..60}; do if grep -q 'Synthetic Wayland seat ready' "$HOME/seat.log"; then break; fi; sleep .1; done
    grep 'Synthetic Wayland seat ready' "$HOME/seat.log"
    exec /app/foldreach --no-sandbox --disable-gpu --disable-dev-shm-usage --remote-debugging-port=9481 \
        --remote-debugging-address=127.0.0.1 --user-data-dir="$HOME/profile" > "$HOME/runtime.log" 2>&1
fi
mkdir -p -m 1777 /tmp/.X11-unix
mkdir -m 700 /tmp/left /tmp/right
HOME=/tmp/left dbus-run-session -- bash /qa/portal.sh host &
host=$!
HOME=/tmp/right DISPLAY=:95 dbus-run-session -- bash /qa/seat.sh 9482 &
viewer=$!
ELECTRON_RUN_AS_NODE=1 /app/foldreach /qa/portal.cjs
wait "$host"
wait "$viewer"
[[ -z "$(find /tmp/left /tmp/right -name '*.dmp' -print -quit)" ]]
echo 'PASS portal test exited cleanly'
