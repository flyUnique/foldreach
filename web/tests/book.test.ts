import test from 'node:test';
import assert from 'node:assert/strict';
import { DeviceBook, Grant, Store } from '../src/core/book';
import { Identity } from '../src/core/protocol';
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
