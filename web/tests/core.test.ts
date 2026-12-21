import {createHash} from 'node:crypto';
import test from 'node:test';
import assert from 'node:assert/strict';
import {
    Identity, Cipher, b64, from64, normalizeInvite, parseInvite, encodeInvite, validateRoute, message, validInput
} from '../src/core/protocol';

const route = { kind: 'lan' as const, address: '100.67.1.8' };
const host = new Identity(new Uint8Array(32).fill(7));
const user = new Identity(new Uint8Array(32).fill(13));
const h = new Identity(new Uint8Array(32).fill(23));
const v = new Identity(new Uint8Array(32).fill(41));

test('validates Swift invitations, private LAN, overlay and coordinator addresses', () => {
    const invite = { key:host.key, route, secret:b64(h.publicKey), expires:1100 };
    const value = encodeInvite(invite);
    assert.deepEqual(parseInvite(value, 1000), invite);
    assert.deepEqual(parseInvite('  ' + value.slice(0, 40) + '\n' + value.slice(40) + '  ', 1000), invite);
    assert.equal(normalizeInvite(' foldreach:1:\u200babc\n'), 'foldreach:1:abc');
    assert.throws(() => parseInvite(value, 1100));
    assert.throws(() => parseInvite(value, 120));
    assert.throws(() => parseInvite('foldreach:1:' + 'YQ=='.repeat(400)));
    for (const address of ['localhost', '::1', '100.128.0.0', '169.254.1.1', '127.0.0.1', '11.0.1.1', '010.0.1.1'])
        assert.throws(() => validateRoute({kind:'lan', address}));
    validateRoute({kind:'mesh', address:'desk.example.org'});
    for (const address of ['localhost', '127.0.0.1', 'host.example:81', 'a.b/x', 'example.org\n', '-a.org'])
        assert.throws(() => validateRoute({kind:'mesh', address}));
});

test('uses asymmetric traffic keys, role-specific pair IDs and sequence numbers', () => {
    assert.equal(host.pair(user.key,true), user.pair(host.key,false));
    assert.notEqual(host.pair(user.key,true), user.pair(host.key,true));
    const a = new Cipher(host, user.key, h, v.publicKey, true);
    const b = new Cipher(user, host.key, v, h.publicKey, false);
    assert.equal(a.code, b.code);
    const packet = a.seal(message('verify'));
    assert.deepEqual(b.open(packet), {verify:{}});
    assert.throws(() => b.open(packet));
    assert.throws(() => a.open(packet));
    assert.throws(() => new Cipher(host, host.key, h, v.publicKey, true));
    assert.throws(() => new Cipher(host, user.key, h, new Uint8Array(32), true));
    assert.deepEqual(from64(b64(packet)), packet);
});

test('only accepts bounded native input fields', () => {
    assert.equal(validInput({pointer:{_0:'move', _1:1, _2:0}}), true);
    assert.equal(validInput({key:{_0:36,_1:true,_2:0}}), true);
    for (const invalid of [{pointer:{_0:'move',_1:NaN,_2:0}},{key:{_0:999,_1:false,_2:0}},
        {key:{_0:8,_1:true,_2:2**32}},{scroll:{_0:1001}},{text:{_0:'🪴'.repeat(33)}},{text:{_0:''}}])
        assert.equal(validInput(invalid), false);
});

test('same key schedule and registration proof as the CryptoKit fixture', () => {
    const cipher = new Cipher(host,user.key,h,v.publicKey,true);
    const material = [cipher.code,host.pair(user.key,true),host.proof(user.key,'t'.repeat(32))].join(':');
    assert.equal(createHash('sha256').update(material).digest('hex'), '917f24d146b42dbea9e4ec37268de61ee3e34f9341eba654cfd75f1d580c162d');
});
