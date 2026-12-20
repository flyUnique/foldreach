import test from 'node:test';
import assert from 'node:assert/strict';
import { SilenceGate, validOpus } from '../src/core/audio';

test('allow one mono 20 ms Opus packet and reject oversized, stereo, duplicate or wrong durations',()=>{
    for(const toc of [8,72,104,120,152,248]) assert.equal(validOpus(Uint8Array.of(toc,1,2)),true);
    for(const toc of [0,76,73,80,144,251]) assert.equal(validOpus(Uint8Array.of(toc,1,2)),false);
    assert.equal(validOpus(new Uint8Array()),false);
    assert.equal(validOpus(new Uint8Array(1277).fill(72)),false);
});

test('flush only five silent frames, resume with the first nonzero sample',()=>{
    const gate=new SilenceGate();
    const packet=new Uint8Array(640);
    let count=0;
    for(let i=0;i<100;i++) if(gate.admit(packet)) count++;
    assert.equal(count,5);
    packet[639]=1;
    assert.equal(gate.admit(packet),true);
    packet[639]=0;
    assert.equal(gate.admit(packet),true);
});
