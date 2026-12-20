#!/bin/sh
set -eu
umask 077
secret="$(cat /run/turn-secret)"
case "$secret" in ''|*[!0-9a-f]*) exit 2;; esac
test "${#secret}" -eq 64
case "$TURN_HOST" in ''|*[!a-zA-Z0-9.-]*) exit 2;; esac
case "$BIND$PUBLIC_IP" in ''|*[!0-9.]*) exit 2;; esac
{
    sed '/^log-file=/d' /defaults.conf
    printf 'no-stdout-log\nlog-file=/dev/null\nsimple-log\n'
    printf 'realm=%s\nstatic-auth-secret=%s\nlistening-ip=%s\nrelay-ip=%s\n' \
        "$TURN_HOST" "$secret" "$BIND" "$BIND"
    if [ "$PUBLIC_IP" != "$BIND" ]; then
        printf 'external-ip=%s/%s\n' "$PUBLIC_IP" "$BIND"
    fi
} >/tmp/turn.conf
unset secret
exec turnserver -c /tmp/turn.conf
