# Sourced by the Linux and Wine test scripts. The caller owns cleanup of the
# temporary directory, Docker network, coordinator and TURN containers.
start_desktop_relay() {
    local work="$1" network="$2" turn_alias="${3:-turn.example.org}"
    export HOST_TOKEN="$(openssl rand -hex 32)" TURN_SECRET="$(openssl rand -hex 32)"
    export FOLDREACH_QA_TOKEN="$HOST_TOKEN"
    export TURN_HOST=turn.example.org RELAY_ONLY=1 CERT_FILE=/tls/cert.pem KEY_FILE=/tls/key.pem
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=FoldreachFixture \
        -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null
    openssl req -new -newkey rsa:2048 -nodes -subj /CN=desk.example.org \
        -keyout "$work/key.pem" -out "$work/req" 2>/dev/null
    printf '%s\n' 'subjectAltName=DNS:desk.example.org' 'basicConstraints=critical,CA:FALSE' \
        'keyUsage=critical,digitalSignature,keyEncipherment' 'extendedKeyUsage=serverAuth' > "$work/ext"
    openssl x509 -req -in "$work/req" -days 1 -extfile "$work/ext" -CA "$work/ca.pem" \
        -CAkey "$work/ca.key" -CAcreateserial -out "$work/cert.pem"
    rm "$work/ca.key"
    turn="$(docker run -d --rm --network "$network" --network-alias "$turn_alias" \
        coturn/coturn@sha256:a00afb5b4890de4df22bbe70379c6b316685dffee297d53cac1271dcb91fab93 \
        -n --no-cli --no-tls --no-dtls --no-multicast-peers --realm=turn.example.org \
        --use-auth-secret --static-auth-secret="$TURN_SECRET" --log-file=stdout)"
    local -a center_args=(-e HOST_TOKEN)
    if [[ "${managed:-0}" == 1 ]]; then
        mkdir -m 733 "$work/policy"
        export ADMIN_TOKEN="$(openssl rand -hex 32)" CONTROL_CENTER=1 STATE_DIR=/qa-managed
        center_args+=(-e ADMIN_TOKEN -e CONTROL_CENTER -e STATE_DIR -v "$work/policy:/policy"
            -v "$PWD/Relay/center.py:/center.py:ro" -v "$PWD/Relay/admin.py:/admin.py:ro"
            -v "$PWD/desktop/tests/managed.py:/managed.py:ro")
    fi
    server="$(docker run -d --rm --network "$network" --network-alias desk.example.org \
        -e TURN_SECRET -e TURN_HOST -e RELAY_ONLY -e CERT_FILE -e KEY_FILE \
        "${center_args[@]}" -v "$work:/tls:ro" -v "$PWD/Relay/server.py:/server.py:ro" python:3.12.13-slim python -B /server.py)"
    if [[ "${managed:-0}" == 1 ]]; then
        docker exec "$server" python -B /managed.py &
        policy_test=$!
    fi
}
