import test from 'node:test';
import assert from 'node:assert/strict';
import { authenticate, request } from '../src/workspace/signaling';
import { Identity, Route, b64, now, random, utf8 } from '../src/core/protocol';
import { Wire } from '../src/platform/wire';
import { features, selectFeatures, allowedFeatures } from '../src/core/features';
import { Transfer, safeFilename, Signal, chunkSize } from '../src/core/transfer';
import { EncoderPlan } from '../src/core/quality';

const route:Route={kind:'lan',address:'10.0.0.3'};
function pair(): [Wire,Wire] {
    const a:Wire=new Wire(async d=>b.push(d),()=>b.close('closed',true));
    const b:Wire=new Wire(async d=>a.push(d),()=>a.close('closed',true));
    return [a,b];
}
test('only authenticated automatic sessions negotiate reconnect; a retry never becomes a new invitation',async()=>{
    const [a,b]=pair();
    const host=new Identity(), viewer=new Identity();
    const [server,client]=await Promise.all([
        authenticate(a,host,{known:new Set([viewer.key]),grants:new Map([[viewer.key,{access:'control',route}]]),cap:'view'}),
        request(b,viewer,{key:host.key,route},'control',undefined,true)
    ]);
    assert.equal(client.automatic,'view');
    assert.equal(server.resumeOnly,true);
    assert.deepEqual(server.features,features);
    a.close();
    const [c,d]=pair();
    const offer={secret:b64(random()),route,key:host.key,expires:now()+280};
    const denied=await Promise.allSettled([
        authenticate(c,host,{known:new Set([viewer.key]),invite:offer}),
        request(d,viewer,{key:host.key,route},'view',undefined,true)
    ]);
    assert.ok(denied.every(item=>item.status==='rejected'));
});
test('capabilities never imply authority, e.g. legacy or view-only cannot transfer',()=>{
    assert.deepEqual(selectFeatures(undefined),[]);
    assert.deepEqual(selectFeatures(['quality','newCapability']),['quality']);
    assert.throws(()=>selectFeatures(['quality',false]));
    assert.deepEqual(new Set(allowedFeatures(features,'view',true,true,true)),new Set(['quality','reconnect']));
    assert.deepEqual(new Set(allowedFeatures(features,'control',false,false,false)),new Set(['quality','transfer']));
    assert.deepEqual(new Set(allowedFeatures(features,'control',true,true,true)),new Set(features));
});
test('filenames cannot escape a user selected destination or impersonate hidden files',()=>{
    for(const name of ['.secret','..','a/b','a\\b','a:com','x\0z','NUL.txt','CoM1','hello.','a\u202eb','a\nb','x'.repeat(161),'😀'.repeat(41)])
        assert.equal(safeFilename(name),false);
    assert.ok(safeFilename('示意图 1.png'));
});
function connection(){
    const queue:(()=>void|Promise<void>)[]=[];
    const chunks:Uint8Array[]=[];
    let updates=0;
    const toB=(x:Signal)=>{ queue.push(()=>b.signal(x)); };
    const toA=(x:Signal)=>{ queue.push(()=>a.signal(x)); };
    const a:Transfer=new Transfer(toB,bytes=>{chunks.push(bytes);queue.push(()=>b.receive(bytes));},()=>{updates++;});
    const b:Transfer=new Transfer(toA,bytes=>queue.push(()=>a.receive(bytes)),()=>{updates++;});
    return {a,b,chunks,updates:()=>updates,drain:async()=>{for(let max=10000;queue.length && max-->0;) await queue.shift()!();},
        next:()=>queue.shift()!(),close:()=>{a.close();b.close();}};
}
test('file transfers require approval, bound the send window and verify integrity before exposing bytes',async t=>{
    const c=connection();t.after(c.close);
    const bytes=Uint8Array.from({length:chunkSize*18+17},(_,i)=>i%251);
    await c.a.offer('file','测试.txt',bytes);await c.drain();
    assert.equal(c.chunks.length,0);
    assert.equal(!!c.b.received,false);
    c.b.accept();
    c.next();
    assert.equal(c.chunks.length,8);
    await c.drain();
    assert.deepEqual(c.b.received?.data,bytes);
    assert.equal(c.a.outgoing,undefined);
    assert.equal(c.chunks[0].length,21+chunkSize);
    assert.equal(c.chunks[0][0],1);
    c.b.dismiss();
    assert.equal(c.b.received,undefined);
    await c.a.offer('text','clipboard.txt',utf8('只在明确同意后才可复制'));
    await c.drain();c.b.decline();await c.drain();
    assert.equal(c.a.outgoing,undefined);
    assert.equal(c.b.received,undefined);
});
test('invalid chunks, digest mismatch, unsolicited acknowledgements and cancellation are handled safely',async t=>{
    const c=connection();t.after(c.close);
    const bytes=new Uint8Array(chunkSize+1);
    assert.throws(()=>c.a.offer('file','x',new Uint8Array()));
    assert.throws(()=>c.a.offer('text','clipboard.txt',new Uint8Array(65537)));
    await c.a.offer('file','sample.bin',bytes);await c.drain();
    assert.throws(()=>c.a.signal({kind:'ack',id:c.a.outgoing!.id,next:1}));
    c.b.accept();c.next();
    c.chunks[0][21]^=1;
    await c.drain();
    assert.equal(c.b.received,undefined);
    assert.equal(c.a.outgoing,undefined);
    await c.a.offer('file','valid.bin',new Uint8Array(chunkSize*10));await c.drain();c.b.accept();c.next();
    c.a.cancel();await c.drain();
    assert.equal(c.b.incoming,undefined);
    c.close();
    assert.throws(()=>c.a.offer('file','x',bytes));
    assert.equal(c.b.received,undefined);
});
test('closing while a digest runs must not announce or resurrect a file',async t=>{
    const c=connection(); t.after(c.close);
    const pending=c.a.offer('file','old.bin',new Uint8Array(1024*1024));
    assert.throws(()=>c.a.offer('file','next.bin',utf8('next')));
    c.a.close();
    await pending;
    await c.drain();
    assert.equal(c.b.incoming,undefined);
    assert.equal(c.a.outgoing,undefined);
});

test('declining while the final chunk is verified never exposes it or acknowledges success',async t=>{
    const c=connection(); t.after(c.close);
    await c.a.offer('file','check.bin',utf8('abc'));
    await c.drain();
    assert.equal(c.b.incoming?.sha256,'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    c.b.accept(); c.next();
    const verifying=c.next();
    assert.equal(c.b.received,undefined);
    c.b.decline();
    await verifying;
    await c.drain();
    assert.equal(c.b.received,undefined);
    assert.equal(c.a.status,'cancelled');
});

test('transfer snapshots bytes before waiting and coalesces UI progress without delaying ACKs',async t=>{
    const c=connection(); t.after(c.close);
    const data=new Uint8Array(chunkSize*96);
    data.fill(7);
    const pending=c.a.offer('file','snapshot.bin',data);
    data.fill(0);
    await pending; await c.drain();
    c.b.accept(); await c.drain();
    assert.equal(c.chunks.length,96);
    assert.equal(c.b.received?.data.at(-1),7);
    assert.equal(c.a.status,'sent');
    assert.ok(c.updates()<32,'avoid a redraw on every acknowledged chunk');
});
test('the file picker can move a full buffer without detaching an unrelated slice',async t=>{
    const c=connection(); t.after(c.close);
    const bytes=new Uint8Array(chunkSize*2+13).fill(49);
    const pending=c.a.offer('file','owned.bin',bytes,'move');
    assert.equal(bytes.byteLength,0);
    await pending;await c.drain();c.b.accept();await c.drain();
    assert.equal(c.b.received?.data.at(-1),49);
    c.b.dismiss();
    const arena=Uint8Array.of(40,41,42,43);
    await c.a.offer('file','slice.bin',arena.subarray(1,3),'move');
    await c.drain();c.b.accept();await c.drain();
    assert.deepEqual(c.b.received?.data,Uint8Array.of(41,42));
    assert.deepEqual(arena,Uint8Array.of(40,41,42,43));
});

test('embedded fallback hash matches the native digest and ignores cancelled work',async t=>{
    const c=connection(); t.after(c.close);
    const source=new Uint8Array(1024*1024+33).fill(111);
    const digest=await crypto.subtle.digest('SHA-256',source);
    const original=Object.getOwnPropertyDescriptor(globalThis,'crypto')!;
    const getRandomValues=crypto.getRandomValues.bind(crypto);
    Object.defineProperty(globalThis,'crypto',{configurable:true,value:{getRandomValues}});
    try {
        const pending=c.a.offer('file','discard.bin',source);
        c.a.cancel();
        await pending;await c.drain();
        assert.equal(Boolean(c.b.incoming),false);
        await c.a.offer('file','second.bin',source);
        await c.drain();
        assert.equal(c.b.incoming?.sha256,Buffer.from(digest).toString('hex'));
        c.b.accept();await c.drain();
        assert.deepEqual(c.b.received?.data,source);
    } finally {Object.defineProperty(globalThis,'crypto',original);}
});

test('adaptive mode downgrades under sustained loss, recovers conservatively, fixed modes stay fixed',()=>{
    const q=new EncoderPlan();
    assert.equal(q.current,'balanced');
    q.observe({loss:.12,latency:400});
    assert.equal(q.current,'balanced');
    q.observe({loss:.12,latency:400});
    assert.equal(q.current,'smooth');
    for(let i=0;i<10;i++)q.observe({loss:0,latency:36,available:16000000});
    assert.equal(q.current,'sharp');
    q.select('balanced');
    for(let i=0;i<5;i++)q.observe({loss:.25,latency:999});
    assert.equal(q.current,'balanced');
    assert.throws(()=>q.select('xx'));
});

test('each transfer direction has one inactivity timer, extended by recent progress',async t=>{
    const c=connection(); t.after(c.close);
    let now=0;
    const tasks=new Map<number,{at:number,run:()=>void}>();
    let created=0;
    t.mock.method(performance,'now',()=>now);
    t.mock.method(globalThis,'setTimeout',(run:()=>void,ms:number)=>{
        tasks.set(++created,{at:now+ms,run});
        return created;
    });
    t.mock.method(globalThis,'clearTimeout',(id:number)=>{ tasks.delete(id); });
    function advance(ms:number) {
        now+=ms;
        for (const [id,task] of tasks) {
            if(task.at>now) continue;
            tasks.delete(id);
            task.run();
        }
    }
    await c.a.offer('file','progress.bin',new Uint8Array(chunkSize*32));
    await c.drain();
    advance(60000);
    c.b.accept();
    for(let i=0;i<14;i++) c.next();
    assert.equal(created,2);
    assert.equal(tasks.size,2);
    advance(89999);
    assert.ok(c.a.outgoing && c.b.incoming);
    advance(1);
    assert.equal(c.a.status,'timeout');
    assert.equal(c.b.status,'timeout');
    assert.equal(tasks.size,0);
    c.close();
    advance(90000);
    assert.equal(tasks.size,0);
});
