import test from 'node:test';
import assert from 'node:assert/strict';
import { ARDHandshake, SegmentWindow, validCredential } from '../src/core/login';
import { concat, utf8 } from '../src/core/protocol';

test('Apple login only offers ARD even when another option precedes it, including split reads', () => {
    const wire = new ARDHandshake();
    assert.deepEqual(wire.feed(utf8('RFB 00')),[]);
    assert.deepEqual(wire.feed(utf8('3.889\n')), [utf8('RFB 003.889\n')]);
    assert.deepEqual(wire.feed(Uint8Array.of(3,1)),[]);
    assert.deepEqual(wire.feed(Uint8Array.of(2,30,0,2)),[Uint8Array.of(1,30)]);
    assert.deepEqual(wire.feed(Uint8Array.of(1)),[]);
    assert.deepEqual(wire.feed(Uint8Array.of(0,7)),[Uint8Array.of(0,2,1,0,7)]);
    assert.deepEqual(wire.feed(Uint8Array.of(3)),[Uint8Array.of(3)]);
    assert.throws(() => new ARDHandshake().feed(concat(utf8('RFB 003.008\n'),Uint8Array.of(2,1,2))));
    assert.throws(() => new ARDHandshake().feed(utf8('RFB 003.003\n')));
    assert.throws(() => new ARDHandshake().feed(concat(utf8('RFB 003.889\n'),Uint8Array.of(0))));
});

test('Apple login rejects truncated, unsupported or oversized key parameters before crypto', () => {
    const hello = concat(utf8('RFB 003.008\n'),Uint8Array.of(1,30));
    for (const params of [[0,0,0,128],[0,1,0,128],[0,2,0,0],[0,2,0,63],[0,2,2,1],[0,2,255,255]]) {
        const wire = new ARDHandshake();
        wire.feed(hello);
        assert.deepEqual(wire.feed(Uint8Array.from(params.slice(0,3))),[]);
        assert.throws(() => wire.feed(Uint8Array.of(params[3])));
    }
    const params = Uint8Array.of(0,2,0,64,123);
    assert.deepEqual(new ARDHandshake().feed(concat(hello,params)),[utf8('RFB 003.008\n'),Uint8Array.of(1,30),params]);
});

test('63-byte maximum and NUL rejection for single-use ARD account fields', () => {
    assert.equal(validCredential(''),false);
    assert.equal(validCredential('test\u0000more'),false);
    assert.equal(validCredential('界'.repeat(21)),true);
    assert.equal(validCredential('界'.repeat(22)),false);
});

test('Apple protocol credit window limits in-flight and queued segments', () => {
    const sent: number[] = [];
    const stream = new SegmentWindow(data => sent.push(data.length));
    stream.write(new Uint8Array(12 * 16384 + 123));
    assert.deepEqual(sent,Array(12).fill(16384));
    stream.acknowledge();
    assert.equal(sent[12],123);
    for (let i=0; i<12; i++) stream.acknowledge();
    assert.throws(() => stream.acknowledge());
    assert.throws(() => stream.write(new Uint8Array(524289)));
    stream.close();
    assert.throws(() => stream.write(new Uint8Array(30)));
});
