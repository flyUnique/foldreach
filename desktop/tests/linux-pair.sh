#!/usr/bin/env bash
set -euo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 ]]
report() {
    echo 'Test process state'
    if [[ -r /sys/fs/cgroup/memory.events ]]; then
        awk '/^(oom|oom_kill) [0-9]+$/ {print "Test container", $1, $2}' /sys/fs/cgroup/memory.events
    fi
    if [[ -r /sys/fs/cgroup/cpu.stat ]]; then
        awk '/^(nr_throttled|throttled_usec) [0-9]+$/ {print "Test container", $1, $2}' /sys/fs/cgroup/cpu.stat
    fi
    ps -eo pid,stat,comm | grep -E 'foldreach|Xvfb|qa-seat|openbox' | head -30 || true
    for home in /tmp/left /tmp/right; do
        if [[ -e "$home/runtime.log" ]]; then
            grep -Ei 'fatal|failed to launch|uncaught|crash|signal|not found' "$home/runtime.log" | cut -c1-120 | tail -5 || true
        fi
        find "$home" -name '*.dmp' -print | head -3
    done
}
trap report ERR
awk 'NR>1 {print "default route present", ($2=="00000000")}' /proc/net/route
# Both X servers otherwise race to create this directory. Xlib can use the
# abstract socket, while the input helper requires the filesystem socket.
mkdir -p -m 1777 /tmp/.X11-unix
for name in left right; do mkdir -m 700 "/tmp/$name"; done
HOME=/tmp/left DISPLAY=:94 dbus-run-session -- bash /qa/seat.sh 9481 &
left=$!
HOME=/tmp/right DISPLAY=:95 dbus-run-session -- bash /qa/seat.sh 9482 &
right=$!
ELECTRON_RUN_AS_NODE=1 /app/foldreach /qa/linux-pair.cjs
for display in :94 :95; do
    export DISPLAY="$display"
    bash /qa/close-workbench.sh
done
wait "$left"
wait "$right"
if find /tmp/left /tmp/right -name '*.dmp' | grep -q .; then report; exit 1; fi
echo 'Both instances shut down cleanly.'
