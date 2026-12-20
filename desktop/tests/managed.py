"""Isolated Docker fixture. Test clients can request only this fixed cap sequence, never the operator token."""
import http.client
import json
import os
import time
from pathlib import Path

assert Path('/.dockerenv').exists() and os.environ.get('CONTROL_CENTER') == '1'
directory = Path('/policy')


def request(method, path, payload=None):
    service = http.client.HTTPConnection('127.0.0.1', 8788, timeout=5)
    try:
        service.request(method, path, json.dumps(payload) if payload else None, headers={
            'Authorization': 'Bearer ' + os.environ['ADMIN_TOKEN'], 'Content-Type': 'application/json'})
        response = service.getresponse()
        assert response.status == 200, response.status
        value = response.read()
        if method == 'GET':
            return json.loads(value)
    finally:
        service.close()


for sequence, cap in enumerate(('view', 'blocked', 'control'), start=1):
    deadline = time.monotonic() + 160
    while not (directory / f'{sequence}-{cap}').exists():
        assert time.monotonic() < deadline
        time.sleep(.1)
    before = request('GET', '/api/status')
    assert len(before['grants']) == 1 and len(before['devices']) == 2
    target = before['grants'][0]
    request('PATCH', '/api/grants/' + target['id'], {'revision': target['revision'], 'cap': cap})
    after = request('GET', '/api/status')
    assert after['grants'][0]['effective'] == cap
    (directory / f'{sequence}-ready').touch(exist_ok=False)
