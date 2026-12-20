'use strict';
const assert=require('node:assert/strict');
const {test}=require('node:test');
const {Wake,scope,nameOf,answer,query,parse,advertisement,records}=require('../src/lan.cjs');

const node={address:'192.168.8.4',netmask:'255.255.255.0',internal:false,mac:'00:11:22:33:44:55',family:'IPv4'};
const privatePeer={key:Buffer.alloc(32,9).toString('base64'),route:{kind:'lan',address:'192.168.8.33'},mac:'02:61:17:26:80:91'};
const local={eth0:[node]};

test('one explicit wake frame only on the directly matching private subnet',async()=>{
    const messages=[];
    const service=new Wake(()=>local,async(...data)=>messages.push(data));
    await service.request(privatePeer);
    const [source,destination,payload]=messages[0];
    assert.equal(source,node.address);
    assert.equal(destination,'192.168.8.255');
    assert.deepEqual(payload,Buffer.from('ff'.repeat(6)+'026117268091'.repeat(16),'hex'));
    await assert.rejects(service.request(privatePeer));
    for(const invalid of [{...privatePeer,mac:'ff:ff:ff:ff:ff:ff'},{...privatePeer,mac:''},
        {...privatePeer,route:{kind:'mesh',address:'test.example.org'}},
        {...privatePeer,route:{kind:'lan',address:'192.168.18.11'}}]) {
        await assert.rejects(new Wake(()=>local,async()=>{}).request(invalid));
    }
    assert.equal(messages.length,1);
    const duplicate={...local,wifi:[{...node,address:'192.168.8.3',mac:'00:11:22:33:44:56'}]};
    await assert.rejects(new Wake(()=>duplicate,async()=>{}).request(privatePeer));
    assert.equal(scope(node,'192.168.8.255'),false);
    assert.equal(scope(node,'192.168.8.0'),false);
    assert.equal(scope(node,'192.168.8.4'),false);
    assert.equal(scope({...node,netmask:'255.255.255.254'},'192.168.8.5'),false);
});

test('discovery handles only Foldreach SRV 46172 on the local network, without user labels or credentials',()=>{
    const name=nameOf(privatePeer.key);
    assert.match(name,/^FR-[a-f0-9]{24}$/);
    const ask=query();
    assert.equal(answer(ask,name),true);
    const packet=advertisement(name,privatePeer.route.address,120);
    assert.equal(packet.includes(Buffer.from(privatePeer.key)),false);
    assert.equal(answer(packet,name),false);
    assert.deepEqual([...records(packet,privatePeer.route.address,node,new Set([name]))],[[name,privatePeer.route.address]]);
    assert.equal(records(packet,'172.20.8.33',node,new Set([name])).size,0);
    assert.equal(records(packet,'192.168.8.34',node,new Set([name])).size,0);
    assert.equal(records(packet,privatePeer.route.address,node,new Set()).size,0);
    assert.equal(records(advertisement(name,privatePeer.route.address,0),privatePeer.route.address,node,new Set([name])).size,0);
    assert.equal(records(packet.subarray(0,-1),privatePeer.route.address,node,new Set([name])).size,0);
    const srv=packet.indexOf(Buffer.from([0xb4,0x5c]));
    assert.ok(srv>0);
    packet[srv]=0;
    assert.equal(records(packet,privatePeer.route.address,node,new Set([name])).size,0);
});

test('mDNS packets with cycles and inflated counts never reach registration',()=>{
    const loop=Buffer.from('000000000001000000000000c00c000c0001','hex');
    assert.throws(()=>parse(loop));
    const invalid=query();
    invalid.writeUInt16BE(32767,4);
    assert.throws(()=>parse(invalid));
    assert.equal(answer(Buffer.alloc(65535),nameOf(privatePeer.key)),false);
});
