import test from 'node:test';
import assert from 'node:assert/strict';
import { DeviceBook, Grant, Store } from '../src/core/book';
import { Identity, shortID } from '../src/core/protocol';
class Memory implements Store {
    data: string | null = null;
    async read() { return this.data; }
    async write(text:string,previous:number) {
        assert.equal(this.data ? JSON.parse(this.data).revision : 0, previous);
        this.data = text;
    }
}

test('a saved controller gets no reverse access, revoke and pause survive reloads', async () => {
    const store = new Memory();
    const book = await DeviceBook.load(store);
    const peer = new Identity().key;
    const grant: Grant = {route:{kind:'lan',address:'10.0.2.25'},access:'control'};
    await book.remember(peer, grant.route);
    await assert.rejects(book.authorize(peer,grant));
    await book.updateGrant(peer,grant);
    const restart = await DeviceBook.load(store);
    await restart.authorize(peer,grant);
    await book.setPaused(true);
    await assert.rejects(restart.authorize(peer,grant));
    await book.setPaused(false);
    await book.updateGrant(peer);
    await assert.rejects(restart.authorize(peer,grant));
    assert.deepEqual(restart.find(peer)?.route, grant.route);
    assert.equal(restart.identity.key,book.identity.key);
    await restart.remove(peer);
    assert.equal(restart.peers.length,0);
});

test('unknown versions and corrupted identity files are never reset', async () => {
    const store = new Memory();
    for (const bad of ['broken','{"version":2}','null','{}','']) {
        store.data = bad;
        await assert.rejects(DeviceBook.load(store));
        assert.equal(store.data,bad);
    }
});

test('native LAN launches are bounded, distinct by endpoint and separate from credentials and recovery',async()=>{
    const store=new Memory();
    const book=await DeviceBook.load(store);
    const rdp={protocol:'rdp' as const,host:'192.168.1.50',port:3389};
    const vnc={...rdp,protocol:'vnc' as const};
    const extra={...rdp,username:'unused',password:'unused'};
    await book.rememberNativeHost(extra);
    await book.rememberNativeHost(vnc);
    await book.rememberNativeHost({...rdp,port:3390});
    await book.rememberNativeHost(rdp);
    const restart=await DeviceBook.load(store);
    assert.deepEqual(restart.nativeHosts.map(h=>[h.protocol,h.port]),[['rdp',3389],['rdp',3390],['vnc',3389]]);
    assert.equal(restart.peers.length,0);
    assert.equal(store.data!.includes('unused'),false);
    assert.equal(JSON.stringify(restart.recovery()).includes(rdp.host),false);
    await restart.removeHost(restart.nativeHosts[0]);
    assert.equal((await DeviceBook.load(store)).nativeHosts.length,2);
    for (let port=1;port<=101;port++) await restart.rememberNativeHost({...rdp,port});
    assert.equal(restart.nativeHosts.length,100);
    assert.equal(restart.nativeHosts[99].port,2);
});

test('bad or duplicate host records never replace a book or become launch targets',async()=>{
    const store=new Memory();
    const book=await DeviceBook.load(store);
    const original=JSON.parse(store.data!);
    const host={protocol:'rdp' as const,host:'192.168.1.40',port:3389,at:1000};
    for (const invalid of [{...host,host:'example.org'},{...host,host:'8.8.8.8'},{...host,port:0},
        {...host,port:65536},{...host,port:1.5}]) {
        await assert.rejects(book.rememberNativeHost(invalid));
        assert.deepEqual(JSON.parse(store.data!),original);
    }
    for (const patch of [{nativeHosts:[host,host]},{nativeHosts:[{...host,at:0}]},
        {nativeHosts:[{...host,protocol:'other'}]},{connectedHosts:[{key:new Identity().key,at:1000}]}]) {
        const data=JSON.stringify({...original,...patch});
        store.data=data;
        await assert.rejects(DeviceBook.load(store));
        assert.equal(store.data,data);
    }
});

test('outbound LAN and mesh hosts keep the latest route and never grant reverse access',async()=>{
    const store=new Memory();
    const book=await DeviceBook.load(store);
    const key=new Identity().key, other=new Identity().key;
    const route={kind:'lan' as const,address:'10.0.0.7'};
    const mesh={kind:'mesh' as const,address:'desk.example.org'};
    const grant:Grant={route,access:'view'};
    await book.remember(key,undefined,grant);
    await book.updateRoute(key,route);
    assert.equal(book.connectedHosts.length,0);
    await book.remember(key,route,undefined,true);
    await book.remember(other,mesh);
    await book.remember(key,route);
    assert.deepEqual(book.connectedHosts.map(h=>h.key),[key,other]);
    await book.updateRoute(key,mesh);
    await assert.rejects(book.remember(key,route,undefined,true));
    await book.removeHost(book.connectedHosts.find(h=>h.key===key)!);
    const restart=await DeviceBook.load(store);
    assert.deepEqual(restart.connectedHosts.map(h=>h.key),[other]);
    assert.deepEqual(restart.find(key)?.route,mesh);
    await restart.authorize(key,grant);
    assert.ok(!restart.find(other)?.grant);
    assert.ok(!JSON.stringify(restart.recovery()).includes('connectedHosts'));
    await restart.remove(other);
    assert.deepEqual(restart.connectedHosts,[]);
    await assert.rejects(restart.remember(other,mesh,undefined,true));
});

test('legacy outbound visits migrate once and delayed activity cannot restore a removed shortcut',async()=>{
    const store=new Memory();
    const book=await DeviceBook.load(store);
    const key=new Identity().key;
    await book.remember(key,{kind:'lan',address:'10.0.0.7'});
    const entry={device:shortID(key),at:1000,seconds:20,hosting:false,mode:'view' as const,path:'lan' as const,ended:'normal' as const};
    const legacy=JSON.parse(store.data!);
    delete legacy.connectedHosts;
    delete legacy.nativeHosts;
    legacy.history=[{...entry,hosting:true,at:4000},entry,{...entry,at:2000}];
    store.data=JSON.stringify(legacy);
    const next=await DeviceBook.load(store);
    assert.deepEqual(next.connectedHosts,[{key,at:2000}]);
    await next.removeHost(next.connectedHosts[0]);
    const restart=await DeviceBook.load(store);
    assert.equal(restart.history.length,3);
    assert.deepEqual(restart.connectedHosts,[]);
    await restart.track(entry);
    assert.deepEqual(restart.connectedHosts,[]);
    await restart.remember(key,restart.find(key)?.route,undefined,true);
    assert.equal(restart.connectedHosts.length,1);
    await restart.clearHistory();
    assert.deepEqual(restart.connectedHosts,[]);
});
