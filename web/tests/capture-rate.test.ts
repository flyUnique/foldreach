import test from 'node:test';
import assert from 'node:assert/strict';
import { ScreenActivity, CaptureRate } from '../src/platform/capture-rate';

function series() {
    const activity=new ScreenActivity();
    let framesEncoded=0,bytesSent=0,timestamp=0;
    function next(size:number,count=6,ms=250,rest:Partial<RTCOutboundRtpStreamStats>={}) {
        framesEncoded+=count;
        bytesSent+=count*size;
        timestamp+=ms;
        return activity.observe({timestamp,framesEncoded,bytesSent,frameWidth:1920,frameHeight:1080,...rest});
    }
    return {activity,next,steady:()=>{for(let i=0;i<12;i++) next(485+i%3);}};
}
test('only sustained, low and stable video traffic qualifies for reduced capture',()=>{
    const {activity,next,steady}=series();
    for(let i=0;i<14;i++) assert.equal(next(7200),false);
    for(let i=0;i<14;i++) assert.equal(next(i%2?350:475),false);
    assert.equal(next(480),false);
    steady();
    assert.equal(next(484),true);
    assert.equal(next(0,0,120),true);
    assert.equal(next(1010,1,80),false,'a single moving cursor frame wakes the screen');
    assert.equal(next(7300,5),false);
    assert.equal(next(480),false);
    steady();
    assert.equal(next(480),true);
    activity.wake();
    assert.equal(next(480),false,'input overrides low bitrate');
});
test('do not lock a constrained link, missing stats, resolution change or restarted counter at low fps',()=>{
    const {activity,next,steady}=series();
    for(let i=0;i<15;i++) assert.equal(next(310,3,250,{qualityLimitationReason:'bandwidth'}),false);
    steady();
    assert.equal(next(480),true);
    assert.equal(next(480,1,180,{frameHeight:720}),false);
    steady();
    assert.equal(next(480,1,180,{bytesSent:15}),false);
    steady();
    assert.equal(next(0,0,1800),false);
    steady();
    assert.equal(activity.observe(undefined),false);
});
test('transport bytes without an encoded or sent frame do not make a still display active',()=>{
    const screen=new ScreenActivity();
    let frames=100,bytes=14000,timestamp=0;
    function sample(count:number,size:number,ms=200,sent=true) {
        frames+=count;
        bytes+=size;
        timestamp+=ms;
        return screen.observe({timestamp,framesEncoded:frames,bytesSent:bytes,
            frameWidth:1920,frameHeight:1080,...(sent?{framesSent:frames}:{})});
    }
    for(let i=0;i<12;i++) sample(1,35);
    assert.equal(sample(0,9297,100),true);
    assert.equal(sample(1,35,100),true,'the next unchanged frame still has its normal size');
    assert.equal(sample(0,9297,100),true);
    assert.equal(sample(1,1120,100),false,'a real update in the next sample wakes immediately');
    for(let i=0;i<12;i++) sample(1,35);
    assert.equal(sample(0,9297,1100),true);
    assert.equal(sample(0,9297,110),false,'traffic without frames cannot mask a stalled stream');
});

test('a delayed or unknown outgoing frame cannot be dismissed as transport-only traffic',()=>{
    for(const pending of ['pending','unknown','advanced']) {
        const screen=new ScreenActivity();
        for(let i=0;i<=10;i++)screen.observe({timestamp:i*200,framesEncoded:100+i,
            ...(pending==='unknown'?{}:{framesSent:pending==='advanced'?99+i:100+i}),
            frameWidth:1920,frameHeight:1080,bytesSent:i*35});
        assert.equal(screen.observe({timestamp:2100,framesEncoded:110,
            ...(pending==='unknown'?{}:{framesSent:pending==='pending'?109:110}),
            frameWidth:1920,frameHeight:1080,bytesSent:9647}),true);
        assert.equal(screen.observe({timestamp:2200,framesEncoded:111,framesSent:111,
            frameWidth:1920,frameHeight:1080,bytesSent:9682}),false,pending);
    }
});

test('an idle sender rechecks a split refresh or late byte counter without missing an actual change',()=>{
    for(const event of ['split','late','motion']) {
        const screen=new ScreenActivity();
        let timestamp=0,frames=50,bytes=25_000;
        function sample(ms:number,count:number,delta:number) {
            timestamp+=ms;
            frames+=count;
            bytes+=delta;
            return screen.observe({timestamp,framesEncoded:frames,framesSent:frames,bytesSent:bytes,
                frameWidth:1920,frameHeight:1080});
        }
        for(let i=0;i<12;i++) sample(200,1,52);
        assert.equal(sample(100,1,event==='split'?5207:0),false,'wake on a newly encoded frame');
        if(event==='split') {
            assert.equal(sample(100,3,4280),false);
            assert.equal(sample(250,7,364),true,'return to the same baseline after a brief burst');
        } else {
            assert.equal(sample(100,2,event==='late'?156:7625),event==='late','keep the frame and byte baselines aligned');
        }
    }
});

test('the Windows sender promptly rechecks a refresh after waking without delaying actual motion',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    const track={readyState:'live',getConstraints:()=>({})} as MediaStreamTrack;
    let timestamp=0,frames=0,bytes=0;
    const sender={track,getStats:async()=>new Map([['v',{
        type:'outbound-rtp',kind:'video',timestamp,framesEncoded:frames,framesSent:frames,
        frameWidth:1920,frameHeight:1080,bytesSent:bytes
    }]])} as unknown as RTCRtpSender;
    const changes:number[]=[];
    const pace=new CaptureRate(sender,track,()=>changes.push(pace.senderLimit??30));
    t.after(()=>pace.close());
    async function sample(ms:number,count:number,send:number) {
        timestamp+=ms;
        frames+=count;
        bytes+=send;
        t.mock.timers.tick(ms);
        await new Promise<void>(resolve=>setImmediate(resolve));
    }
    for(let i=0;i<9;i++) await sample(250,6,210);
    assert.deepEqual(changes,[5]);
    await sample(100,1,9530);
    assert.deepEqual(changes,[5,30],'a new frame must wake immediately');
    await sample(100,3,105);
    assert.deepEqual(changes,[5,30,5],'a short burst need not remain active for 250 ms');
    await sample(100,1,911);
    await sample(100,3,7300);
    await sample(250,6,14800);
    await sample(250,6,210);
    assert.deepEqual(changes,[5,30,5,30],'continued motion needs the normal recovery period');
});

test('a short refresh burst does not keep a still screen busy',()=>{
    const {next,steady}=series();
    steady();
    assert.equal(next(480),true);
    assert.equal(next(9100,1,170),false);
    assert.equal(next(2100,1,130),false);
    assert.equal(next(480,6,240),true);
    for(let i=0;i<7;i++) assert.equal(next(1600),false);
    assert.equal(next(480),false);
});

test('a delayed idle request cannot overwrite input and closed captures stop polling',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    const changes:number[]=[];
    let release=()=>{};
    let requests=0;
    const track={
        readyState:'live',
        getConstraints:()=>({width:{ideal:2560},frameRate:{ideal:30,max:30}}),
        applyConstraints:async (c:MediaTrackConstraints)=>{
            assert.deepEqual(c.width,{ideal:2560});
            const cap=(c.frameRate as ConstrainDoubleRange).max!;
            changes.push(cap);
            if(cap===5 && changes.length===1) await new Promise<void>(r=>{release=r;});
        }
    } as MediaStreamTrack;
    const sender={track,getStats:async ()=>{
        requests++;
        return new Map([['v',{type:'outbound-rtp',kind:'video',timestamp:requests*250,
            framesEncoded:requests*6,bytesSent:requests*6*467,frameWidth:1920,frameHeight:1080}]]);
    }} as unknown as RTCRtpSender;
    const pacing=new CaptureRate(sender,track);
    const tick=async()=>{t.mock.timers.tick(500);await new Promise<void>(r=>setImmediate(r));};
    for(let i=0; i<14; i++) await tick();
    assert.deepEqual(changes,[5]);
    pacing.wake();
    release();
    await tick();
    assert.deepEqual(changes,[5,30]);
    pacing.hint(true);
    const before=requests;
    await tick();
    assert.equal(requests,before);
    pacing.hint(false);
    await tick();
    assert.deepEqual(changes,[5,30,5,30]);
    pacing.hint(true);
    await tick();
    t.mock.timers.tick(4500);
    await tick();
    assert.ok(requests>before);
    assert.equal(changes.at(-1),30);
    pacing.close();
    const total=requests;
    await tick();
    assert.equal(requests,total);
});

test('temporary stats loss retries and a rejected restore retains the desktop size',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    const changes:MediaTrackConstraints[]=[];
    let requests=0;
    const track={
        readyState:'live',
        getConstraints:()=>({width:{ideal:2560},height:{ideal:1440},frameRate:{ideal:30,max:30}}),
        applyConstraints:async (c:MediaTrackConstraints)=>{
            changes.push(c);
            if(changes.length===2) throw Error('overconstrained');
        }
    } as MediaStreamTrack;
    const sender={track,getStats:async ()=>{
        requests++;
        if(requests===1) throw Error('stats unavailable');
        return new Map();
    }} as unknown as RTCRtpSender;
    const pacing=new CaptureRate(sender,track);
    t.after(()=>pacing.close());
    for(let i=0;i<2;i++) {
        t.mock.timers.tick(3000);
        await new Promise<void>(r=>setImmediate(r));
    }
    assert.equal(requests,2);
    pacing.hint(true);
    await new Promise<void>(r=>setImmediate(r));
    pacing.wake();
    await new Promise<void>(r=>setImmediate(r));
    assert.equal(changes.length,3);
    assert.deepEqual(changes[2],{width:{ideal:2560},height:{ideal:1440}});
    t.mock.timers.tick(8000);
    assert.equal(requests,2);
});
