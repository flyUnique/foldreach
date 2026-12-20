#!/bin/bash
# No host listeners, ambient service credentials, external networks or system trust changes.
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=desk.example.org \
    -addext 'subjectAltName=DNS:desk.example.org' -keyout "$work/secret.key" -out "$work/cert.pem" 2>/dev/null
docker run --rm --pull=never --network=none --read-only --cap-drop=ALL --security-opt=no-new-privileges \
    --tmpfs /state:mode=0700 -v "$work:/test:ro" -v "$PWD/server.py:/src/server.py:ro" \
    -v "$PWD/admin.py:/src/admin.py:ro" -v "$PWD/center.py:/src/center.py:ro" \
    -v "$PWD/panel:/src/panel:ro" -v "$PWD/qa/tls.py:/src/qa.py:ro" \
    python:3.12.13-slim@sha256:229a2c5bfa27522db7815ea81f9bed70af17ccb9de9fc7ad142b1877b5830d36 \
    python -B -W error /src/qa.py
