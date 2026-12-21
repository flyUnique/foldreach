#!/usr/bin/env python3
"""Black-box checks of the packaged gateway, with a temporary loopback-only certificate."""

from http.client import HTTPSConnection
from pathlib import Path
import platform
import socket
import ssl
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
OS = platform.system().lower()
ARCH = {'aarch64': 'arm64', 'arm64': 'arm64', 'x86_64': 'amd64', 'amd64': 'amd64'}[platform.machine().lower()]
BINARY = ROOT / 'dist/gateway' / (f'foldreach-gateway-{OS}-{ARCH}' + ('.exe' if OS == 'windows' else ''))


class PackagedGateway(unittest.TestCase):
    def test_bad_settings(self):
        for inputs in ([], ['-lan', '127.0.0.1'], ['-mesh', 'example.org:80'], ['-lan', '192.168.1.0/24'],
                       ['-lan', '192.168.1.6', '-listen', '0.0.0.0:3000'],
                       ['-mesh', 'desk.example.org', '-origin', 'http://desk.example.org']):
            with self.subTest(inputs=inputs):
                result = subprocess.run([BINARY, *inputs], capture_output=True, timeout=4)
                self.assertIn(result.returncode, (1, 2))

    def test_serving(self):
        with tempfile.TemporaryDirectory() as staging:
            work = Path(staging)
            cert, key = work / 'cert.pem', work / 'key.pem'
            proof = work / 'MP_verify_0123456789abcdef.txt'
            proof.write_bytes(b'PublicTokenExampleOnly\n')
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                            '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
                            '-keyout', key, '-out', cert], stderr=subprocess.DEVNULL, check=True)
            ctx = ssl.create_default_context(cafile=str(cert))
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                port = listener.getsockname()[1]
            addr = f'127.0.0.1:{port}'
            origin = f'https://{addr}'

            def fetch(route, status=200, headers=None, method='GET'):
                conn = HTTPSConnection('127.0.0.1', port, context=ctx, timeout=3)
                try:
                    conn.request(method, route, headers=headers or {})
                    response = conn.getresponse()
                    self.assertEqual(response.status, status, route)
                    self.assertEqual(response.getheader('Cache-Control'), 'no-store')
                    self.assertEqual(response.getheader('Referrer-Policy'), 'no-referrer')
                    self.assertIn("frame-ancestors 'none'", response.getheader('Content-Security-Policy'))
                    self.assertEqual(response.getheader('X-Content-Type-Options'), 'nosniff')
                    self.assertIn('display-capture=()', response.getheader('Permissions-Policy'))
                    return response.read()
                finally:
                    conn.close()

            with subprocess.Popen([BINARY, '-listen', addr, '-origin', origin, '-cert', cert, '-key', key,
                                   '-verification', proof, '-mesh', 'desk.example.org', '-lan', '192.168.2.3'],
                                  cwd=work, stdout=subprocess.DEVNULL) as proc:
                try:
                    for _ in range(50):
                        self.assertIsNone(proc.poll())
                        try:
                            fetch('/', method='HEAD')
                            break
                        except ConnectionRefusedError:
                            time.sleep(.05)
                    else:
                        self.fail('Gateway never listened on loopback')
                    for file in ['app.js', 'app.css', 'index.html', 'icon.png', 'NOTICE.txt', 'LICENSE', 'NOTICE']:
                        self.assertEqual(fetch('/'+file), (ROOT/'web/build'/file).read_bytes(), file)
                    self.assertEqual(fetch('/?client=wechat'), fetch('/'))
                    self.assertEqual(fetch('/'+proof.name), proof.read_bytes())
                    fetch('/'+proof.name+'?debug', 404)
                    for name in ['/cert.pem', '/key.pem', '/other', '/site/README.md', '/../../key.pem']:
                        fetch(name, 404)
                    fetch('/', 403, {'Host': 'other.example.org'})
                    fetch('/', 403, method='POST')
                    fetch('/signal/mesh/desk.example.org', 403)
                    fetch('/signal/lan/192.168.2.3', 403, {'Origin': 'https://other.example.org'})
                    fetch('/signal/mesh/other.example.org', 403, {'Origin': origin})
                    fetch('/signal/lan/192.168.2.3?alias=other', 403, {'Origin': origin})
                    fetch('/signal/lan/192.168.2.3', 426, {'Origin': origin})
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        proc.wait(timeout=3)


if __name__ == '__main__':
    unittest.main(verbosity=2)
