import test from 'node:test';
import assert from 'node:assert/strict';
import { DeviceBook, Grant, Store, sameGrant } from '../src/core/book';
import { Identity, Route, fingerprint, json, utf8 } from '../src/core/protocol';
import { Wire } from '../src/platform/wire';
import { policyCheck, register } from '../src/workspace/signaling';

const mesh: Route = {kind:'mesh',address:'desk.example.org'};
const host = new Identity();
const peer = new Identity().key;
const grant: Grant = {route:mesh,access:'control',proof:host.proof(peer,'X'.repeat(32)),managed:true};

export class MemoryBook implements Store {
    data: string|null = null;
    async read() { return this.data; }
    async write(value:string, previous:number) {
        assert.equal(previous, this.data ? JSON.parse(this.data).revision:0);
        assert.equal(JSON.parse(value).revision,previous+1);
        this.data = value;
    }
}
test('v1 authorization upgrades on write, never opts into management and cannot lose an active restriction',async () => {
    const store=new MemoryBook();
    const old={...grant,managed:undefined};
    store.data=JSON.stringify({version:1,revision:4,seed:host.privateSeed(),paused:false,peers:[{key:peer,grant:old}]});
    const before=store.data;
    const a=await DeviceBook.load(store);
    assert.equal(store.data,before);
    assert.equal(a.identity.key,host.key);
    assert.ok(!a.find(peer)?.grant?.managed);
    await a.authorize(peer,old);
    assert.equal(sameGrant(old,grant),false);
    await a.updateGrant(peer,grant);
    assert.equal(JSON.parse(store.data).version,2);
    await assert.rejects(a.authorize(peer,old));
    await (await DeviceBook.load(store)).authorize(peer,grant);
    for (const invalid of [{...grant,managed:'yes'},{access:'control',managed:true,route:{kind:'lan',address:'10.1.1.1'}}]) {
        const current=JSON.parse(store.data);
        current.peers[0].grant=invalid;
        store.data=JSON.stringify(current);
        await assert.rejects(DeviceBook.load(store));
    }
});
function fixture(responses:unknown[]) {
    const writes:unknown[]=[];
    let closed=false;
    const wire=new Wire(async data=>{ writes.push(json(data)); },()=>{closed=true;});
    responses.forEach(x=>wire.push(utf8(JSON.stringify(x))));
    return {writes,open:async()=>wire,closed:()=>closed};
}
const accounts={user:'test',password:'x'.repeat(32)};
const paired={status:'paired',server:'turn.example.org',relayOnly:true,host:accounts,viewer:accounts};
const command={room:host.pair(peer,true),token:grant.proof,managed:true,hostID:fingerprint(host.key),
    viewerID:fingerprint(peer),platform:'linux'};
test('opt in requires a managed coordinator at both boundaries, cap is explicit; no device IDs on legacy registration',async()=>{
    const signal=new AbortController().signal;
    const good={status:'waiting',managed:true};
    const limited={...paired,managed:true,access:'view'};
    const remote=(g:Grant,f:ReturnType<typeof fixture>)=>register(host,mesh,signal,()=>{},
        {peer,grant:g,platform:'linux'},f.open);
    const sample=fixture([good,limited]);
    const result=await remote(grant,sample);
    assert.equal(result.cap,'view');
    assert.deepEqual(sample.writes,[{protocol:'foldreach/1',role:'online',...command}]);
    result.wire.close();
    const plain=fixture([{status:'waiting'},paired]);
    const basic=await remote({...grant,managed:false},plain);
    assert.deepEqual(plain.writes,[{protocol:'foldreach/1',role:'online',room:command.room,token:command.token}]);
    basic.wire.close();
    for (const replies of [[good,paired],[{status:'waiting'},limited],[good,{...limited,access:'admin'}]]) {
        const bad=fixture(replies);
        await assert.rejects(remote(grant,bad));
        assert.ok(bad.closed());
    }
});
test('live checks fail closed and never turn view into control',async()=>{
    const ok={status:'policy',managed:true,access:'view'};
    const check=(payload:unknown,mode:'view'|'control')=>{
        const f=fixture([payload]);
        return policyCheck(host,peer,grant,mode,'linux',new AbortController().signal,f.open)
            .finally(()=>{assert.ok(f.closed());assert.deepEqual(f.writes,[{protocol:'foldreach/1',role:'policy',...command}]);});
    };
    await check(ok,'view');
    await assert.rejects(check(ok,'control'));
    for (const value of [{...ok,managed:false},{status:'unavailable'},{...ok,access:'any'},{...ok,status:'online'}])
        await assert.rejects(check(value,'view'));
});
