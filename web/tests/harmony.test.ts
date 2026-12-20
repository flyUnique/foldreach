import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { Frames, validTarget, checkDNS } from '../../harmonyos/entry/src/main/ets/network/Policy';

test('HarmonyOS keeps fragmented frames separate and caps buffers',() => {
    const got: number[] = [];
    const receiver = new Frames(data => got.push(data.length));
    receiver.feed(Uint8Array.of(0,0,0).buffer);
    receiver.feed(Uint8Array.of(2,1).buffer);
    receiver.feed(Uint8Array.of(2,0,0,0,1,7).buffer);
    assert.deepEqual(got,[2,1]);
    assert.throws(()=>receiver.feed(Uint8Array.of(0,4,0,1).buffer));
    assert.ok(validTarget('lan','192.168.1.7'));
    assert.ok(validTarget('mesh','desk.example.org'));
    assert.equal(validTarget('mesh','10.0.0.1'),false);
    assert.equal(validTarget('lan','127.0.0.1'),false);
    assert.equal(validTarget('lan','10.01.0.1'),false);
});

test('HarmonyOS requires a matching DNS SAN on top of system trust',() => {
    const folder=mkdtempSync(path.join(tmpdir(),'fr-cert-'));
    try {
        const result=spawnSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-days','1',
            '-subj','/CN=untrusted.test','-addext','subjectAltName=DNS:desk.example.org,DNS:*.node.example.org,URI:https://uri.example.org',
            '-keyout',path.join(folder,'k'),'-outform','DER','-out',path.join(folder,'test.der')]);
        assert.equal(result.status,0);
        const der = new Uint8Array(readFileSync(path.join(folder,'test.der')));
        assert.ok(checkDNS(der,'desk.example.org'));
        assert.ok(checkDNS(der,'a.node.example.org'));
        for (const bad of ['untrusted.test','uri.example.org','node.example.org','sub.sub.node.example.org','desk.invalid']) {
            assert.equal(checkDNS(der,bad),false);
        }
        assert.equal(checkDNS(der.slice(0,-1),'desk.example.org'),false);
    } finally { rmSync(folder,{force:true,recursive:true}); }
});

import { SaveJob } from '../../harmonyos/entry/src/main/ets/storage/SaveJob';
test('Harmony only presents complete, bounded documents to the system picker',()=>{
    const token='1'.repeat(32);
    const bytes=Uint8Array.of(3,5);
    for(const name of ['../bad','NUL.txt','bad:stream','a.exe\u202e','name.'])
        assert.throws(()=>new SaveJob(token,name,5));
    const job=new SaveJob(token,'source.txt',4);
    job.append(token,0,bytes);
    assert.throws(()=>job.append(token,0,bytes));
    assert.throws(()=>job.seal(token));
    job.append(token,2,bytes);
    assert.deepEqual(job.seal(token),Uint8Array.of(3,5,3,5));
    assert.throws(()=>job.seal(token));
    job.clear();
    assert.deepEqual(job.data,new Uint8Array(4));
});
