# Both synthetic desktops share the bench.example.org network namespace.
# Only that source may send to the private limiter. The caller owns cleanup.
start_limited_turn() {
    local network="$1" kbps="$2" jitter="$3" following="${4:-}" seed="${5:-123}"
    local delay_ms="${6:-13}" change_after="${7:-}"
    limiter="$(docker run -d --init --network "$network" --network-alias turn.example.org \
        --read-only --memory=128m --memory-swap=128m --user 1000:1000 \
        -v "$PWD/desktop/tests/turn_limit.py:/turn_limit.py:ro" -e "QA_KBPS=$kbps" -e "QA_THEN=$following" \
        -e "QA_CHANGE_AFTER=$change_after" -e "QA_JITTER=$jitter" -e "QA_SEED=$seed" -e "QA_DELAY_MS=$delay_ms" \
        python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36 \
        python -B /turn_limit.py)"
}

finish_limited_turn() {
    docker stop -t 3 "$limiter" >/dev/null
    docker logs "$limiter" | grep '^LIMIT '
    [[ "$(docker wait "$limiter")" == 0 ]]
    docker rm "$limiter" >/dev/null
    limiter=""
}
