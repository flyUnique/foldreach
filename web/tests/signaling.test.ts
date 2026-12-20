import test from 'node:test';
import assert from 'node:assert/strict';
import { Fault, Identity, Route, b64, message, now, random, utf8 } from '../src/core/protocol';
import { Wire } from '../src/platform/wire';
import { authenticate, join, request } from '../src/workspace/signaling';

const route: Route = {kind:'lan',address:'10.10.0.7'};
const host = new Identity(), controller = new Identity();
const target = {key:host.key,route};
function pair(): [Wire,Wire] {
    const a: Wire = new Wire(async d => b.push(d),()=>b.close('closed',true));
    const b: Wire = new Wire(async d => a.push(d),()=>a.close('closed',true));
    return [a,b];
}

test('first connection needs verification and can be downgraded to view',async () => {
    const [a,b] = pair();
    const invite = {...target,secret:b64(random()),expires:now()+300};
    const [server,client] = await Promise.all([
        authenticate(a,host,{known:new Set(),invite}),request(b,controller,target,'control',invite.secret)
    ]);
    assert.equal(server.code,client.code);
    assert.equal(server.automatic,undefined);
    await client.send(message('confirm'));
    assert.equal((await server.receive())[0],'confirm');
    await server.send(message('grant','view'));
    assert.deepEqual(await client.receive(),['grant',{_0:'view'}]);
    a.close();
});

test('resume uses a fresh exchange, rejects a stranger, cannot exceed the host grant',async () => {
    const policy = {known:new Set<string>(),grants:new Map([[controller.key,{route,access:'view' as const}]])};
    const [a,b] = pair();
    const [server,client] = await Promise.all([authenticate(a,host,policy),request(b,controller,target,'control')]);
    assert.equal(server.automatic,'view');
    assert.equal(client.automatic,'view');
    a.close();
    const [c,d] = pair();
    const denied = await Promise.allSettled([authenticate(c,host,policy),request(d,new Identity(),target,'control')]);
    assert.ok(denied.every(x=>x.status === 'rejected'));
});

test('queued frames drain on EOF and an aborted read is released',async () => {
    const [a,b] = pair();
    await a.send(new Uint8Array([1]));
    a.close();
    assert.equal((await b.receive())[0],1);
    await assert.rejects(b.receive());
    const [c,d] = pair();
    const abort = new AbortController();
    c.bind(abort.signal);
    const waiting = c.receive();
    abort.abort();
    await assert.rejects(waiting);
    await assert.rejects(d.send(new Uint8Array(1)));
});

test('a saved connection can cross a short coordinator registration gap without repeating authentication',async () => {
    const mesh = {kind:'mesh' as const,address:'desk.example.org'};
    const policy = {known:new Set<string>(),grants:new Map([[controller.key,{route:mesh,access:'view' as const}]])};
    let count = 0;
    const links: Promise<unknown>[] = [];
    const open = async () => {
        const [a,b] = pair();
        const status = ++count === 1 ? 'unavailable' : 'paired';
        links.push((async () => {
            await a.receive();
            await a.send(utf8(JSON.stringify({status})));
            if (status === 'paired') return authenticate(a,host,policy);
        })());
        return b;
    };
    const link = await join(controller,{...target,route:mesh},'control',new AbortController().signal,undefined,open);
    assert.equal(link.automatic,'view');
    assert.equal(count,2);
    await Promise.all(links);
    link.wire.close();
});

test('temporary invitations, authentication failures and cancelled requests never loop',async () => {
    const cancel = new AbortController();
    let count = 0;
    const unavailable = async () => { count++; throw new Fault('unavailable'); };
    await assert.rejects(join(controller,target,'control',cancel.signal,b64(random()),unavailable),/unavailable/);
    assert.equal(count,1);
    await assert.rejects(join(controller,target,'control',cancel.signal,undefined,async () => {
        count++;
        return new Wire(async () => { throw new Fault('unavailable'); },()=>{});
    }),/unavailable/);
    assert.equal(count,2);
    const pending = join(controller,target,'view',cancel.signal,undefined,unavailable);
    setTimeout(()=>cancel.abort(),5);
    await assert.rejects(pending,/closed/);
    assert.equal(count,3);
});

test('a saved target stays bounded and only transient unavailability qualifies for retry',async () => {
    const signal = new AbortController().signal;
    let count = 0;
    await assert.rejects(join(controller,target,'view',signal,undefined,async () => {
        count++;
        throw new Fault('unavailable');
    }),/unavailable/);
    assert.equal(count,3);
    for (const reason of ['unauthorized','invalid','permission','declined'] as const) {
        let attempts = 0;
        await assert.rejects(join(controller,target,'control',signal,undefined,async () => {
            attempts++;
            throw new Fault(reason);
        }),new RegExp(reason));
        assert.equal(attempts,1);
    }
});
