#!/usr/bin/env bash
set -Eeuo pipefail
[[ -f /.dockerenv && "$(id -u)" != 0 && -n "$DISPLAY" ]]
report() {
    if [[ -f /tmp/helper.log ]]; then
        grep -Eo 'Synthetic video failed (closed|renderer|exception|incomplete|invalid|timeout|socket|target|fixture|setup|ice|transport|render)' /tmp/helper.log | head -1 || :
    fi
    grep -E '^oom(_kill)? ' /sys/fs/cgroup/memory.events || :
    echo 'Wine process state'
    for f in /proc/[0-9]*/comm; do cat "$f" 2>/dev/null || :; done | sort | uniq -c | head -n 28
    echo "Windows dumps $(find "$HOME" -iname '*.dmp' | wc -l | tr -d ' ')"
    if [[ -f /tmp/runtime.log ]]; then
        echo "Chromium DNS failures $(grep -ic 'Failed to resolve address' /tmp/runtime.log || :)"
        grep -Eio 'FATAL:[a-z0-9_./\\-]+\.(cc|cpp|h|c):[0-9]+' /tmp/runtime.log | sort | uniq -c | head -n 5 || :
        echo "Fatal and crash markers $(grep -icE 'fatal|uncaught|crash|process gone|deadlock|assertion' /tmp/runtime.log || :)"
    fi
    # Repeated DebugPrint exceptions can obscure the first error. Keep codes and counts only.
    for file in /tmp/abi /tmp/runtime.log; do
        [[ -f "$file" ]] || continue
        grep -Eio 'dispatch_exception code[ =]+[0-9a-f]+' "$file" | sort | uniq -c | head -n 12 || :
        echo "Unhandled markers in ${file##*/} $(grep -ic 'unhandled' "$file" || :)"
    done
}
trap report ERR
wine64 wineboot --init
wine64 /tests/input-arm64.test.exe -test.v -test.run 'Test(WindowsInputRecords|CleanupAndLock|Mappings|Validation)$'
openbox >/tmp/openbox 2>&1 &
# This disposable desktop has no sound card. Supply an ALSA null sink for Chromium's device probe.
printf '%s\n' 'pcm.!default { type null }' > "$HOME/.asoundrc"
# Launch from a Windows parent with Windows standard handles. No changes to the packaged client.
launch() {
    rm -f /tmp/runtime.log /tmp/helper.log /tmp/abi
    FOLDREACH_TEST_SURFACE=1 WINEDEBUG=err+all,trace+seh,trace+process \
        wine64 /tests/input-arm64.test.exe -test.run '^TestPackagedApplication$' -test.v \
        2> >(grep --line-buffered -ioE 'dispatch_exception code[ =]+(0x)?[0-9a-f]+|unhandled' >/tmp/abi) &
    pid=$!
}
close_window() {
    bash /qa/close-workbench.sh --wine
}
finish() {
    wait "$pid"
    [[ "$(head -c 6 "$WINEPREFIX/drive_c/profiles/qa/devices/book.db")" == 'FRD1E:' ]]
    if find "$HOME" -iname '*.dmp' | grep -q . ||
        grep -Eiq 'dispatch_exception code[ =]+(0x)?c000001d' /tmp/abi /tmp/runtime.log; then
        report
        exit 1
    fi
    local failures
    failures="$(grep -ic 'Failed to resolve address' /tmp/runtime.log || :)"
    echo "Chromium DNS failures $failures"
    [[ "$failures" == 0 ]]
    echo 'PASS Windows encrypted book created, no illegal instruction or crash dump, desktop closed.'
}

if [[ "${VIDEO_ROUNDS:-0}" != 0 ]]; then
    for ((run=1; run<=VIDEO_ROUNDS; run++)); do
        echo "Windows synthetic video round $run"
        launch
        for i in {1..250}; do
            if ! kill -0 "$pid" 2>/dev/null; then report; exit 1; fi
            if [[ -s "$WINEPREFIX/drive_c/profiles/qa/devices/book.db" ]] &&
                xdotool search --onlyvisible --name '^Foldreach$' >/dev/null 2>&1; then break; fi
            sleep .1
        done
        [[ $i -lt 250 ]]
        WINEDEBUG=-all FOLDREACH_TEST_SURFACE=1 ELECTRON_RUN_AS_NODE=1 \
            timeout -k 2 48 wine64 'Z:\bundle\Foldreach.exe' 'Z:\video.cjs' 9481 >/tmp/helper.log 2>&1
        grep -Eo '\{"sent":\[[0-9]+,[0-9]+,[0-9]+\],"decoded":\[[0-9]+,[0-9]+,[0-9]+\],"codecs":\["(VP8|VP9|AV1|H264|H265)","(VP8|VP9|AV1|H264|H265)","(VP8|VP9|AV1|H264|H265)"\]\}' /tmp/helper.log
        close_window
        finish
    done
    exit 0
fi

if [[ "${FOLDREACH_VIDEO_TEST:-}" == pages && "$DISPLAY" == :94 ]]; then
    bash /qa/paired-scene.sh &
fi
launch
for i in $(seq 1 1600); do
    if [[ -f /signals/test-window && ! -f /signals/observed ]]; then
        FOLDREACH_TEST_SURFACE=1 wine64 /tests/input-arm64.test.exe -test.run '^TestSyntheticWindow$' -test.v >/tmp/observer.log 2>&1 &
        observation=$!
        for j in $(seq 1 80); do
            if grep -q 'Synthetic window ready' /tmp/observer.log; then touch /signals/ready; break; fi
            sleep .1
        done
        wait "$observation" || { tail -n 8 /tmp/observer.log; report; exit 1; }
        touch /signals/observed
    fi
    if [[ -f /signals/stop ]]; then
        close_window
        break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        result=0
        wait "$pid" || result=$?
        echo "Windows application exited unexpectedly, status $result"
        report
        exit 1
    fi
    sleep .1
done
finish
wineserver64 -k || true
