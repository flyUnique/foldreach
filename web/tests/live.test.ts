import test from 'node:test';
import assert from 'node:assert/strict';
import { LiveTools, Target } from '../src/workspace/live';
import { features, Feature } from '../src/core/features';
import { Fields, utf8 } from '../src/core/protocol';
import { DeviceBook, Store } from '../src/core/book';

function tools(host=false, allowed:readonly Feature[]=features) {
    const frames: Fields[]=[];
    const records:string[]=[];
    const target:Target={
        send:frame=>frames.push(frame),
        chunk:()=>{},
        change:()=>{},
        fail:r=>{records.push(r);},
        switchDisplay:async i=>{records.push('screen'+i);return {width:200,height:150};},
        resize:({width,height})=>records.push(width+'x'+height),
        quality:value=>records.push(String(value)),
        audio:async (enabled,opus)=>{records.push(enabled?'unmute':'mute');return enabled?(opus?'opus':'pcm'):false;}
    };
    const live=new LiveTools(host,allowed,target);
    live.start({width:100,height:50},host?2:1);
    return {frames,records,live,target};
}
test('input pauses until the requested display has been acknowledged with valid dimensions',async()=>{
    const client=tools(),server=tools(true);
    assert.deepEqual(client.frames,[{kind:'query'}]);
    server.live.receive(client.frames[0]);
    client.live.receive(server.frames[0]);
    client.live.selectDisplay(1);
    assert.equal(client.live.switching,true);
    assert.throws(()=>client.live.receive(server.frames[0]));
    server.live.receive(client.frames[1]);
    assert.equal(server.live.switching,true);
    await new Promise(resolve=>setTimeout(resolve,1));
    assert.equal(server.live.switching,false);
    client.live.receive(server.frames[1]);
    assert.equal(client.live.switching,false);
    assert.deepEqual(client.records,['100x50','200x150']);
    assert.throws(()=>client.live.receive({...server.frames[1],count:1}));
    assert.throws(()=>server.live.receive({kind:'switchDisplay',index:3}));
    client.live.close();server.live.close();
});
test('stale screen changes cannot update a later session, and optional features require negotiation',async()=>{
    const host=tools(true);
    host.live.receive({kind:'switchDisplay',index:1});
    host.live.close();
    await Promise.resolve();
    assert.deepEqual(host.frames,[]);
    const limited=tools(true,['quality']);
    limited.live.receive({kind:'quality',profile:'smooth'});
    assert.deepEqual(limited.records,['smooth']);
    for(const kind of ['audio','query','offer','done','switchDisplay']) assert.throws(()=>limited.live.receive({kind}));
    assert.throws(()=>limited.live.binary(new Uint8Array([2])));
    assert.equal(limited.live.transfer,undefined);
});
test('live transfers require per-item consent and a host cannot push audio unsolicited',async()=>{
    const host=tools(true),viewer=tools();
    assert.throws(()=>viewer.live.receive({kind:'audio',enabled:true}));
    const frame=new Uint8Array(641);frame[0]=2;
    assert.throws(()=>viewer.live.binary(frame));
    assert.throws(()=>host.live.binary(frame));
    await host.live.transfer!.offer('text','clipboard.txt',utf8('test'));
    viewer.live.receive(host.frames[0]);
    assert.equal(viewer.live.transfer!.incoming?.data,undefined);
    viewer.live.transfer!.decline();
    host.live.receive(viewer.frames[1]);
    assert.equal(host.live.transfer!.status,'cancelled');
    assert.equal(host.live.transfer!.outgoing,undefined);
    host.live.close(); viewer.live.close();
});
test('Opus requires both endpoint support and the existing active audio permission',async()=>{
    const host=tools(true), viewer=tools(), old=tools(true,['audioPCM']);
    const limited=tools(true,['quality']);
    for(const side of [limited,viewer]) {
        assert.throws(()=>side.live.receive({kind:'audio',enabled:true,codec:'opus'}));
        assert.throws(()=>side.live.binary(Uint8Array.of(3,72,1)));
    }
    assert.throws(()=>host.live.receive({kind:'audio',enabled:true,codec:'aac'}));
    host.live.receive({kind:'audio',enabled:true,codec:'opus'});
    old.live.receive({kind:'audio',enabled:true});
    await Promise.resolve();
    assert.deepEqual(host.frames.at(-1),{kind:'audio',enabled:true,codec:'opus'});
    assert.deepEqual(old.frames.at(-1),{kind:'audio',enabled:true});
    const fallback=tools(true);
    fallback.target.audio=async()=>'pcm';
    fallback.live.receive({kind:'audio',enabled:true,codec:'opus'});
    await Promise.resolve();
    assert.deepEqual(fallback.frames.at(-1),{kind:'audio',enabled:true});
    for(const x of [limited,viewer,host,old,fallback]) x.live.close();
});

test('view-only and old grants cannot acquire audio or other screens through migration',async()=>{
    let store:string|null=null;
    const disk:Store={read:async()=>store,write:async data=>{store=data;}};
    const book=await DeviceBook.load(disk);
    const key=Buffer.alloc(32,21).toString('base64');
    const route={kind:'lan' as const,address:'10.1.1.1'};
    await book.remember(key,route,{route,access:'control'});
    const grant={route,access:'control' as const,audio:true,display:true};
    await assert.rejects(book.authorize(key,grant));
    await assert.rejects(book.updateGrant(key,{...grant,access:'view'}));
    await book.updateGrant(key,grant);
    await book.authorize(key,grant);
    await book.updateGrant(key,{route,access:'control',display:true});
    await assert.rejects(book.authorize(key,grant));
});
