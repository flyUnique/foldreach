import test from 'node:test';
import assert from 'node:assert/strict';
import { Identity, Route } from '../src/core/protocol';
import { endpoints } from '../src/core/policy';
import { Peer } from '../src/core/book';

const keys = Array.from({length:5},() => new Identity().key);
const lan: Route = {kind:'lan',address:'192.168.30.4'};
const mesh: Route = {kind:'mesh',address:'desk.example.org'};
const devices: Peer[] = [
    {key:keys[0],grant:{access:'control',route:lan}},
    {key:keys[1],route:mesh,grant:{access:'view',route:lan}},
    {key:keys[2],grant:{access:'control',route:mesh,proof:'1'.repeat(64)}},
    {key:keys[3],grant:{access:'view',route:mesh,proof:'2'.repeat(64)}},
    {key:keys[4],route:lan}
];

test('per-device grants share one LAN listener, never one mesh registration',() => {
    const groups = endpoints(devices,[lan.address],true);
    assert.equal(groups.length,3);
    assert.deepEqual([...groups[0].grants.keys()],[keys[0],keys[1]]);
    assert.deepEqual([...groups[1].grants.keys()],[keys[2]]);
    assert.deepEqual([...groups[2].grants.keys()],[keys[3]]);
    assert.equal(groups.some(group => group.grants.has(keys[4])),false);
});

test('a missing interface cannot switch to another. No control without OS capability',() => {
    const groups = endpoints(devices,['10.0.0.8'],false);
    assert.equal(groups.length,2);
    assert.equal(groups[0].grants.get(keys[2])?.access,'control');
    assert.equal(groups[0].allowed.get(keys[2])?.access,'view');
    assert.equal(groups[1].allowed.get(keys[3])?.access,'view');
});

test('opt-in follows a single known interface after DHCP, not a reused IP or ambiguous adapter',()=>{
    const binding='8'.repeat(64);
    const pinned=[{key:keys[0],grant:{access:'control' as const,route:lan,advertise:true,binding}}];
    const newAddress='10.22.3.4';
    const moved=endpoints(pinned,[lan.address,newAddress],true,{[lan.address]:'2'.repeat(64),[newAddress]:binding});
    assert.equal(moved.length,1);
    assert.equal(moved[0].route.address,newAddress);
    assert.equal(moved[0].grants.get(keys[0])?.route.address,lan.address);
    assert.equal(endpoints(pinned,[lan.address],true,{[lan.address]:'2'.repeat(64)}).length,0);
    assert.equal(endpoints(pinned,[newAddress,'10.22.3.5'],true,{[newAddress]:binding,'10.22.3.5':binding}).length,0);
});
