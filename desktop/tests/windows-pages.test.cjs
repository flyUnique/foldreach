'use strict';

const test=require('node:test');
const assert=require('node:assert/strict');

test('Wine page timings wait for all eight submissions and count only the matching page',()=>{
    const {summarizePages}=require('./windows-pages.cjs');
    const changes=Array.from({length:8},(_,i)=>2000*(i+1));
    const frames=changes.map((t,i)=>({
        marker:i+1,expectedDisplayTime:t+100,captureTime:t+80
    }));
    frames[1].marker=1;
    frames[2].expectedDisplayTime=8001;
    assert.deepEqual(summarizePages(changes,{origin:0,frames}),{
        count:8,missing:2,first_frame_ms:[100,null,null,100,100,100,100,100]
    });
    assert.throws(()=>summarizePages(changes.slice(1),{origin:0,frames}));
    assert.throws(()=>summarizePages(changes,{origin:0,frames:[]}));
});

test('cross-system clocks must agree to within the query interval',()=>{
    const {clockCheck}=require('./windows-pages.cjs');
    assert.equal(clockCheck([{start:1000,value:1003,end:1006},{start:1010,value:1011,end:1012}]),2);
    assert.throws(()=>clockCheck([]));
    assert.throws(()=>clockCheck([{start:1000,value:1480,end:1001}]));
    assert.throws(()=>clockCheck([{start:1000,value:1000,end:999}]));
    assert.throws(()=>clockCheck([{start:1000,value:1000,end:1291}]));
});

test('two-scene measurements reject a new or stalled video stream',()=>{
    const {videoRate}=require('./windows-pages.cjs');
    const start={time:100,frames:5,id:'same'};
    const end={time:10100,frames:280,id:'same'};
    assert.equal(videoRate(start,end),27.5);
    for(const change of [{id:'other'},{time:100},{frames:5},{frames:undefined}])
        assert.throws(()=>videoRate(start,{...end,...change}));
});
