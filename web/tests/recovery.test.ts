import test from 'node:test';
import assert from 'node:assert/strict';
import { DeviceBook, Store, normalizeMac } from '../src/core/book';
import { Identity, shortID } from '../src/core/protocol';
import { sealRecovery, openRecovery } from '../src/core/recovery';

function memory(): Store {
    let data:string|null=null;
    return {
        async read(){ return data; },
        async write(text,prior){ assert.equal(data===null ? 0:JSON.parse(data).revision,prior); data=text; }
    };
}
test('local labels, group, monitor choices, wake target and bounded activity survive restart',async()=>{
    const store=memory(), book=await DeviceBook.load(store);
    const key=new Identity().key;
    await book.remember(key,{kind:'lan',address:'192.168.1.31'});
    await book.label(key,' 客厅电脑 ','家里','02-23-45-67-89-ab');
    assert.equal(book.find(key)?.name,'客厅电脑');
    assert.equal(book.find(key)?.mac,'02:23:45:67:89:AB');
    for(const mac of ['ff:ff:ff:ff:ff:ff','00:00:00:00:00:00','01:00:00:00:00:01','invalid','0a:b:12:34:56:78'])
        assert.throws(()=>normalizeMac(mac));
    await assert.rejects(book.label(key,'a\nb','x',''));
    for (let i=0;i<85;i++) await book.track({device:shortID(key),at:1100+i,seconds:30,hosting:false,mode:'control',path:'lan',ended:'normal'});
    const next=await DeviceBook.load(store);
    assert.equal(next.history.length,80);
    assert.equal(next.history[0].at,1184);
    assert.equal(next.find(key)?.group,'家里');
    await next.remove(key);
    assert.equal(next.history.length,0);
});
test('encrypted recovery restores an empty installation once, preserving outgoing contacts but no incoming rights',async()=>{
    const source=await DeviceBook.load(memory());
    const key=new Identity().key;
    const passphrase=crypto.randomUUID();
    const route={kind:'mesh' as const,address:'desk.example.org'};
    await source.remember(key,route,{access:'control',proof:source.identity.proof(key,'X'.repeat(32)),route,managed:true});
    await source.label(key,'家庭电脑','家里','');
    const out=source.recovery();
    assert.equal(JSON.stringify(out).includes('grant'),false);
    await assert.rejects(sealRecovery(out,'1234'));
    const encrypted=await sealRecovery(out,passphrase);
    assert.equal(new TextDecoder().decode(encrypted).includes('desk.example.org'),false);
    await assert.rejects(openRecovery(encrypted,passphrase+'x'));
    const broken=encrypted.slice();
    broken[broken.length-1]^=1;
    await assert.rejects(openRecovery(broken,passphrase));
    const clean=await openRecovery(encrypted,passphrase);
    const store=memory();
    const target=await DeviceBook.load(store);
    const prior=target.identity.key;
    await assert.rejects(target.restore({...clean,peers:[{key,grant:{access:'view',route}}]}));
    assert.equal(target.identity.key,prior);
    await target.restore(clean);
    const reopened=await DeviceBook.load(store);
    assert.equal(reopened.identity.key,source.identity.key);
    assert.equal(reopened.find(key)?.name,'家庭电脑');
    assert.equal(reopened.find(key)?.grant,undefined);
    assert.equal(reopened.paused,true);
    const bytes=await store.read();
    await assert.rejects(reopened.restore(clean));
    assert.equal(await store.read(),bytes);
});
