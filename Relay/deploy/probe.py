"""Local service checks. Only aggregate, non-identifying values go to stdout."""

import asyncio
import http.client
import json
import os
from pathlib import Path
import socket
import ssl
import sys


def admin(path, auth=False):
    origin = os.environ["ADMIN_ORIGIN"]
    port = int(os.environ["ADMIN_PORT"])
    headers = {"Host": origin.split("://")[1] if origin else f"127.0.0.1:{port}"}
    if auth:
        from server import read_secret
        headers["Authorization"] = "Bearer " + read_secret("ADMIN_TOKEN")
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request("GET", path, headers=headers)
        response = conn.getresponse()
        if response.status != 200:
            raise OSError()
        return json.loads(response.read())
    finally:
        conn.close()


def client_context():
    """Use the deployed certificate as a local anchor. External trust is a separate client-side check."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
    context.hostname_checks_common_name = False
    context.load_verify_locations(os.environ["CERT_FILE"])
    return context


def verify_credentials():
    """Exercise the real TLS stack in memory, with no port, DNS query or running coordinator."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(os.environ["CERT_FILE"], os.environ["KEY_FILE"], password="")
    outgoing, incoming = ssl.MemoryBIO(), ssl.MemoryBIO()
    client = client_context().wrap_bio(incoming, outgoing, server_hostname=os.environ["SIGNAL_DOMAIN"])
    server = context.wrap_bio(outgoing, incoming, server_side=True)
    pending = [client, server]
    while pending:
        for peer in pending.copy():
            try:
                peer.do_handshake()
                pending.remove(peer)
            except ssl.SSLWantReadError:
                pass
        if pending and not (incoming.pending or outgoing.pending):
            raise OSError()


def status():
    context = client_context()
    host = os.environ["BIND"]
    address = "127.0.0.1" if host == "0.0.0.0" else host
    with socket.create_connection((address, 46173), timeout=3) as sock:
        with context.wrap_socket(sock, server_hostname=os.environ["SIGNAL_DOMAIN"]) as channel:
            cert = Path(os.environ["CERT_FILE"]).read_text().partition("-----END CERTIFICATE-----")
            if channel.getpeercert(True) != ssl.PEM_cert_to_DER_cert(cert[0] + cert[1]):
                raise OSError()
    data = admin("/api/status", auth=True)
    service = data["service"]
    return dict(instance=service["instance"], managed=len(data["grants"]),
                waiting=service["waiting"], nodes=len(service["nodes"]),
                reachable=sum(item["healthy"] is True for item in service["nodes"]))


try:
    if sys.argv[1] == "certificate":
        verify_credentials()
    elif sys.argv[1] == "instance":
        from admin import instance_id
        print(instance_id())
    elif sys.argv[1] == "turn":
        from server import probe_turn
        if not asyncio.run(probe_turn(sys.argv[2])):
            raise OSError()
    else:
        admin("/readyz")
        if sys.argv[1] == "status":
            print(json.dumps(status()))
except (KeyError, ValueError, OSError, http.client.HTTPException):
    sys.exit("Service probe failed")
