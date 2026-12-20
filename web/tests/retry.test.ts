import { test } from 'node:test';
import assert from 'node:assert/strict';
import { nextAttempt, waitToRetry, recoverable } from '../src/workspace/retry';

test('a new connection is attempted only for interrupted authorized desktops, with a finite budget',()=>{
    const initial={retry:0,canRecover:false};
    assert.equal(nextAttempt(initial,'network'),0);
    assert.equal(nextAttempt({...initial,canRecover:true,started:Date.now()},'network'),1);
    for(const problem of ['locked','unauthorized','invalid','closed','signIn','declined','permission',undefined] as const) {
        assert.equal(nextAttempt({...initial,retry:2},problem),0);
    }
    for(const problem of ['network','timeout','unavailable'] as const) {
        assert.equal(nextAttempt({...initial,retry:2},problem),3);
        assert.equal(nextAttempt({...initial,retry:5},problem),0);
    }
    assert.equal(nextAttempt({retry:3,canRecover:false,started:Date.now()},'network'),0);
    assert.equal(nextAttempt({retry:5,canRecover:true,started:Date.now()},'network'),0);
    assert.equal(nextAttempt({retry:5,canRecover:true,started:Date.now()-130000},'network'),1);
});
test('suspend and manual stop release waiters immediately; an online event can wake the current attempt',async()=>{
    const signal=new AbortController();
    const events=new EventTarget();
    const cancelled=waitToRetry(3,signal.signal,events);
    signal.abort();
    await assert.rejects(cancelled);
    await assert.rejects(waitToRetry(1,signal.signal,events));
    const second=waitToRetry(3,new AbortController().signal,events);
    events.dispatchEvent(new Event('online'));
    await second;
});
test('the active session can distinguish a network interruption from stop and login loss',()=>{
    for(const phase of ['live','login','negotiating'] as const) for(const error of ['network','closed',undefined] as const) {
        const session={phase,automatic:true,hosting:false};
        assert.equal(recoverable(session,true,error),error==='network' && phase==='live');
        assert.equal(recoverable({...session,automatic:false},true,error),false);
        assert.equal(recoverable({...session,hosting:true},true,error),false);
        assert.equal(recoverable(session,false,error),false);
    }
});
