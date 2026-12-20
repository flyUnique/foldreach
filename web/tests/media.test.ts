import test from 'node:test';
import assert from 'node:assert/strict';
import { Media } from '../src/platform/media';

function endpoint(host:boolean,finished:()=>void,mode:'capture'|'sender'='capture',mesh=false,
    setCodecPreferences?:(codecs:RTCRtpCodec[])=>void) {
    let stops=0,detachments=0,closed=0,transceivers=0;
    const track={kind:'video',onended:null as (()=>void)|null,stop:()=>{stops++;}};
    const channel={readyState:'connecting',close:()=>{},onopen:null,onmessage:null,onerror:null,onclose:null};
    const sender={track:track as unknown as MediaStreamTrack};
    const peer={
        ondatachannel:null,oniceconnectionstatechange:null,ontrack:null as ((e:{track:typeof track})=>void)|null,
        createDataChannel:()=>channel,addTransceiver:()=>({sender,setCodecPreferences}),
        getReceivers:()=>host?[]:[{track}],
        getTransceivers:()=>[{stop:()=>{assert.equal(closed,0);transceivers++;}}],
        removeTrack:(item:unknown)=>{assert.equal(item,sender);detachments++;},
        close:()=>{closed++;}
    };
    const previous=globalThis.RTCPeerConnection;
    const previousStream=globalThis.MediaStream;
    try {
        Object.assign(globalThis,{RTCPeerConnection:class { constructor(){return peer;} },MediaStream:class {}});
        const noop=()=>{};
        const media=new Media(host,mesh?{server:'turn.example.org',user:'test',password:'test',relayOnly:true}:undefined,{
            video:noop,ended:finished,opened:noop,path:noop,stats:noop,input:noop,
            extra:noop,binary:noop,login:noop,segment:noop
        },mode);
        if(!host) peer.ontrack!({track});
        return {media,track,peer,channel,counts:()=>({closed,stops,detachments,transceivers})};
    } finally {
        Object.assign(globalThis,{RTCPeerConnection:previous,MediaStream:previousStream});
    }
}
test('closing detaches local tracks, stops remote tracks and removes all callbacks once',()=>{
    let stale=0;
    for(const host of [true,false]) {
        const {media,track,peer,channel,counts}=endpoint(host,()=>{stale++;});
        const ended=track.onended;
        media.close();
        media.close();
        ended?.();
        assert.equal(stale,0);
        assert.deepEqual(counts(),{closed:1,stops:host?0:1,detachments:host?1:0,transceivers:1});
        for(const callback of [track.onended,peer.ontrack,peer.ondatachannel,peer.oniceconnectionstatechange,
            channel.onopen,channel.onmessage,channel.onerror,channel.onclose]) assert.equal(callback,null);
    }
});

test('receiver adds a temporary jitter buffer only after sustained network variation',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,track,channel,peer}=endpoint(false,()=>{});
    t.after(()=>media.close());
    const changes:(number|null)[]=[];
    const receiver={
        track,
        get jitterBufferTarget(){return changes.at(-1)??null;},
        set jitterBufferTarget(v:number|null){changes.push(v);}
    };
    let latency=.001,jitter:number|undefined=.015,stamp=0,packetsLost=0,freezeCount=0;
    Object.assign(peer,{
        getReceivers:()=>[receiver],
        getStats:async()=>new Map<string,object>([
            ['link',{type:'transport',selectedCandidatePairId:'path'}],
            ['path',{type:'candidate-pair',currentRoundTripTime:latency}],
            ['video',{type:'inbound-rtp',id:'video',timestamp:stamp+=3000,bytesReceived:stamp*20,
                kind:'video',jitter,packetsLost,freezeCount}]
        ])
    });
    const open=Object.assign(channel,{readyState:'open',bufferedAmount:0,send:()=>{}});
    const tick=async()=>{t.mock.timers.tick(3000);await flush();};
    Reflect.apply(open.onopen!,open,[]);
    await flush();
    await tick();
    latency=.075;
    await tick();
    jitter=.001;
    await tick();
    jitter=.009;
    await tick();
    await tick();
    assert.deepEqual(changes,[],'an uneven but uninterrupted stream should stay responsive');
    packetsLost++;
    await tick();
    assert.deepEqual(changes,[]);
    freezeCount++;
    await tick();
    packetsLost++;
    await tick();
    assert.deepEqual(changes,[60]);
    jitter=undefined;
    await tick();
    await tick();
    assert.deepEqual(changes,[60]);
    await tick();
    assert.deepEqual(changes,[60,null]);
    media.close();
    jitter=.010;
    await tick();
    await tick();
    assert.deepEqual(changes,[60,null]);
});

test('a receiver with its own buffer preference keeps it on a jittery route',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,track,channel,peer}=endpoint(false,()=>{});
    t.after(()=>media.close());
    const receiver={track,jitterBufferTarget:25};
    let step=0;
    Object.assign(peer,{
        getReceivers:()=>[receiver],
        getStats:async()=>new Map<string,object>([
            ['video',{type:'inbound-rtp',kind:'video',id:'v',jitter:.018,timestamp:++step*3000,
                bytesReceived:step*750000,packetsLost:step}],
            ['path',{type:'candidate-pair',currentRoundTripTime:.090}],
            ['link',{type:'transport',selectedCandidatePairId:'path'}]
        ])
    });
    const open=Object.assign(channel,{readyState:'open',bufferedAmount:0,send:()=>{}});
    Reflect.apply(open.onopen!,open,[]);
    await flush();
    t.mock.timers.tick(3000);
    await flush();
    t.mock.timers.tick(3000);
    await flush();
    assert.equal(receiver.jitterBufferTarget,25);
});


function publisher(mode:'capture'|'sender',mesh=false) {
    const {media,peer,channel,track}=endpoint(true,()=>{},mode,mesh);
    const video=Object.assign(track,{
        readyState:'live',getConstraints:()=>({}),getSettings:()=>dimensions,
        applyConstraints:async()=>{constraints++;}
    }) as unknown as MediaStreamTrack;
    let constraints=0;
    const dimensions={width:2560,height:1440};
    const updates:RTCRtpEncodingParameters[]=[];
    const sender=Object.assign(peer.addTransceiver().sender,{
        replaceTrack:async(t:MediaStreamTrack)=>{sender.track=t;},
        getStats:async()=>new Map(),
        getParameters:()=>({encodings:[{...updates.at(-1)}]}),
        setParameters:async(p:RTCRtpSendParameters)=>{updates.push(p.encodings[0]);}
    });
    Object.assign(peer,{getStats:async()=>new Map()});
    const open=Object.assign(channel,{readyState:'open',bufferedAmount:0,send:()=>{}});
    return {media,video,dimensions,updates,sender,peer,constraints:()=>constraints,open:()=>Reflect.apply(open.onopen!,open,[])};
}

test('the heartbeat matches the live video source and ignores intentional sender pacing',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,peer,video,updates,open}=publisher('sender');
    t.after(()=>media.close());
    let seq=0;
    Object.assign(peer,{getStats:async()=>{
        seq++;
        return new Map<string,object>([
            ['source',{type:'media-source',kind:'video',frames:seq*84}],
            ['vp8',{type:'codec',mimeType:'video/VP8'}],
            ['video',{type:'outbound-rtp',kind:'video',id:'video',codecId:'vp8',mediaSourceId:'source',
                frameWidth:1920,frameHeight:1080,timestamp:seq*3000,bytesSent:seq*675000,framesEncoded:seq*18}]
        ]);
    }});
    await media.publish(video);
    open();
    await flush();
    const tick=async()=>{t.mock.timers.tick(3000);await flush();};
    for(let i=0;i<2;i++){
        media.screenIdle(true);
        await tick();
    }
    assert.equal(updates.at(-1)?.maxFramerate,5);
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,4/3);
    media.wakeCapture();
    await tick();
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,4/3);
    await tick();
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,2);
    assert.equal(updates.at(-1)?.maxBitrate,4_000_000);
    assert.equal(updates.at(-1)?.maxFramerate,30);
    media.select('balanced');
    await flush();
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,4/3);
});
test('a provisional display size is corrected on the next heartbeat without a quality change',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,video,dimensions,updates,open}=publisher('capture');
    t.after(()=>media.close());
    await media.publish(video);
    assert.equal(updates[0].scaleResolutionDownBy,4/3);
    open();
    await flush();
    assert.equal(updates.length,1);
    Object.assign(dimensions,{width:1920,height:1080});
    t.mock.timers.tick(3000);
    await flush();
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,1);
    Object.assign(dimensions,{width:1440,height:2560});
    t.mock.timers.tick(3000);
    await flush();
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,4/3);
    t.mock.timers.tick(3000);
    await flush();
    assert.equal(updates.length,3);
});
test('a scaled AV1 sender keeps detail across idle and resumes capture immediately',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    for(const codec of ['AV1','av1','H264','VP8']) {
        const {media,video,sender,constraints}=publisher('capture');
        const get=sender.getParameters;
        sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/'+codec}]});
        try {
            await media.publish(video);
            assert.ok((get().encodings[0].scaleResolutionDownBy??1)>1);
            for(let step=1;step<=2;step++) {
                media.screenIdle(true);
                await flush();
                if(step===1) media.screenIdle(false);
                else media.wakeCapture();
                await flush();
                assert.equal(constraints(),2*step);
                assert.equal(video.contentHint,codec.toUpperCase()==='AV1'?'detail':'motion',codec);
                t.mock.timers.tick(500);
                assert.equal(video.contentHint,'detail');
            }
        } finally { media.close(); }
    }
});

test('capture wake briefly prioritizes motion and restores detail without delaying a second wake',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,video,constraints}=publisher('capture');
    t.after(()=>media.close());
    await media.publish(video);
    const idle=async()=>{
        media.screenIdle(true);
        await flush();
        assert.equal(video.contentHint,'detail');
    };
    const wake=async()=>{
        media.wakeCapture();
        await flush();
        assert.equal(video.contentHint,'motion');
    };
    media.wakeCapture();
    assert.equal(video.contentHint,'detail');
    await idle();
    await wake();
    t.mock.timers.tick(275);
    await idle();
    await wake();
    t.mock.timers.tick(275);
    assert.equal(video.contentHint,'motion','first timer must not reset the second wake');
    media.screenIdle(false);
    t.mock.timers.tick(180);
    assert.equal(video.contentHint,'detail');
    assert.equal(constraints(),4);
    await idle();
    await wake();
    media.close();
    assert.equal(video.contentHint,'detail');
    video.contentHint='motion';
    t.mock.timers.tick(5000);
    assert.equal(video.contentHint,'motion','closed session must release the track');
});

test('unscaled desktops and unavailable sender settings can resume without a hint switch',async t=>{
    const {media,video,dimensions,sender,constraints}=publisher('capture');
    t.after(()=>media.close());
    Object.assign(dimensions,{width:1920,height:1080});
    await media.publish(video);
    for(const supported of [true,false]) {
        if(!supported) sender.getParameters=()=>{throw Error('sender is changing');};
        media.screenIdle(true);
        await flush();
        media.screenIdle(false);
        await flush();
        assert.equal(video.contentHint,'detail');
    }
    assert.equal(constraints(),4);
});

test('sender-only pacing and other content hints are left alone on wake',async t=>{
    for(const mode of ['capture','sender'] as const) {
        const {media,video}=publisher(mode);
        t.after(()=>media.close());
        await media.publish(video);
        const initial=mode==='sender'?'detail':'text';
        video.contentHint=initial;
        media.screenIdle(true);
        await flush();
        media.wakeCapture();
        await flush();
        assert.equal(video.contentHint,initial);
    }
});

test('sender pacing leaves the display source intact and restores the selected quality after wake',async t=>{
    const {media,video,updates,constraints}=publisher('sender');
    t.after(()=>media.close());
    await media.publish(video);
    media.screenIdle(true);
    await flush();
    assert.equal(updates.at(-1)?.maxFramerate,5);
    media.select('smooth');
    await flush();
    assert.equal(updates.at(-1)?.maxFramerate,18);
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,2);
    media.screenIdle(true);
    await flush();
    media.wakeCapture();
    await flush();
    assert.deepEqual(updates.map(x=>x.maxFramerate),[30,5,18,5,18]);
    assert.equal(constraints(),0);
});
test('a rejected sender update does not discard a newer wake request',async t=>{
    const {media,video,updates,sender}=publisher('sender');
    t.after(()=>media.close());
    await media.publish(video);
    media.screenIdle(true);
    await flush();
    const set=sender.setParameters;
    let attempts=0;
    sender.setParameters=async p=>{
        if(++attempts===1) throw Error('pending display configuration');
        await set(p);
    };
    media.wakeCapture();
    media.select('smooth');
    await flush();
    assert.equal(updates.at(-1)?.maxFramerate,18);
    assert.equal(attempts,2);
});

test('a delayed sender limit cannot override input or a replacement display',async t=>{
    const {media,video,updates,sender}=publisher('sender');
    t.after(()=>media.close());
    await media.publish(video);
    let release=()=>{};
    const set=sender.setParameters;
    sender.setParameters=async p=>{
        if(p.encodings[0].maxFramerate===5) await new Promise<void>(resolve=>{release=resolve;});
        await set(p);
    };
    media.screenIdle(true);
    media.wakeCapture();
    release();
    await flush();
    assert.deepEqual(updates.map(x=>x.maxFramerate),[30,5,30]);
    sender.setParameters=set;
    media.screenIdle(true);
    await flush();
    await media.publish({...video,getSettings:()=>({width:1280,height:720})});
    assert.equal(updates.at(-1)?.maxFramerate,30);
    assert.equal(updates.at(-1)?.scaleResolutionDownBy,1);
});

function candidatePeer() {
    const {peer,media}=endpoint(true,()=>{});
    const pc=Object.assign(peer,{
        iceGatheringState:'gathering',
        onicecandidate:null as ((event:{candidate:{type:string}|null})=>void)|null,
        onicegatheringstatechange:null as (()=>void)|null,
        localDescription:{sdp:'a=candidate:test typ host'},
        createOffer:async()=>({type:'offer'}),
        setLocalDescription:async()=>{}
    });
    return {pc,media};
}

const flush=()=>new Promise<void>(resolve=>setImmediate(resolve));
test('a complete gathering returns the latest candidate without advancing a polling clock',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    const {pc,media}=candidatePeer();
    try {
        const pending=media.offer();
        await flush();
        assert.equal(typeof pc.onicegatheringstatechange,'function');
        pc.localDescription.sdp='a=candidate:second typ host';
        pc.iceGatheringState='complete';
        pc.onicegatheringstatechange?.();
        assert.equal(await pending,pc.localDescription.sdp);
        assert.equal(pc.onicegatheringstatechange,null);
        assert.equal(pc.onicecandidate,null);
    } finally { media.close(); }
});
test('first relay bounds gathering and repeated candidates never extend the grace period',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    for(const early of [false,true]) {
        const {pc,media}=candidatePeer();
        try {
            if(early) pc.localDescription.sdp='a=candidate:early typ relay';
            let ready=false;
            const pending=media.offer().then(value=>{ready=true;return value;});
            await flush();
            assert.equal(typeof pc.onicecandidate,'function');
            pc.onicecandidate?.({candidate:{type:'relay'}});
            t.mock.timers.tick(399);
            pc.localDescription.sdp='a=candidate:later typ relay';
            pc.onicecandidate?.({candidate:{type:'relay'}});
            await flush();
            assert.equal(ready,false);
            t.mock.timers.tick(1);
            assert.equal(await pending,pc.localDescription.sdp);
            assert.equal(pc.onicecandidate,null);
        } finally { media.close(); }
    }
});
test('final ICE deadline rejects an empty result, and closing a peer releases pending callbacks',async t=>{
    t.mock.timers.enable({apis:['setTimeout']});
    for(const close of [true,false]) {
        const {pc,media}=candidatePeer();
        try {
            if(!close) pc.localDescription.sdp='';
            const rejected=assert.rejects(media.offer());
            await flush();
            assert.equal(typeof pc.onicecandidate,'function');
            t.mock.timers.tick(7900);
            pc.onicecandidate?.({candidate:{type:'relay'}});
            if(close) media.close();
            else t.mock.timers.tick(100);
            await rejected;
            assert.equal(pc.onicecandidate,null);
            assert.equal(pc.onicegatheringstatechange,null);
        } finally { media.close(); }
    }
});

test('a delayed relay notification cannot restart the timer after session close',async t=>{
    const schedule=t.mock.method(globalThis,'setTimeout');
    const {pc,media}=candidatePeer();
    const rejected=assert.rejects(media.offer());
    await flush();
    const late=pc.onicecandidate;
    media.close();
    await rejected;
    const count=schedule.mock.callCount();
    late?.({candidate:{type:'relay'}});
    assert.equal(schedule.mock.callCount(),count);
});

test('both local and cross-network hosts prefer AV1 without removing VP8, H264 profiles or retransmission',()=>{
    const original=globalThis.RTCRtpSender;
    let choices:RTCRtpCodec[][]=[];
    const set=(list:RTCRtpCodec[])=>choices.push(list);
    const codecs=['VP8','rtx','H264','AV1','h264','red'].map(name=>({mimeType:'video/'+name,clockRate:90000}));
    const host=(mesh:boolean,choose:(list:RTCRtpCodec[])=>void)=>endpoint(true,()=>{},'capture',mesh,choose).media.close();
    try {
        Object.assign(globalThis,{RTCRtpSender:{getCapabilities:()=>({codecs:Object.freeze([...codecs])})}});
        endpoint(false,()=>{},'capture',true,set).media.close();
        assert.equal(choices.length,0);
        host(false,set);
        host(true,set);
        const preferred=[codecs[3],codecs[0],codecs[1],codecs[2],codecs[4],codecs[5]];
        assert.deepEqual(choices,[preferred,preferred]);
        host(true,()=>{throw Error('unsupported preference');});
        choices=[];
        Object.assign(globalThis,{RTCRtpSender:{getCapabilities:()=>({codecs:codecs.slice(0,2)})}});
        host(true,set);
        assert.deepEqual(choices,[]);
    } finally { Object.assign(globalThis,{RTCRtpSender:original}); }
});

test('a constrained AV1 start stays small from the first frame through the early sample',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,peer,sender,video,open}=publisher('capture',true);
    t.after(()=>media.close());
    Object.assign(sender,{track:null});
    const get=sender.getParameters;
    sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/AV1'}]});
    open();
    await flush();
    await media.publish(video);
    assert.equal(media.plan.target.width,768);
    let calls=0;
    Object.assign(peer,{getStats:async()=>{
        calls++;
        return new Map<string,object>([
            ['codec',{mimeType:'video/AV1'}],
            ['video',{type:'outbound-rtp',id:'v',kind:'video',timestamp:1000,
                codecId:'codec',bytesSent:116_700,framesEncoded:13,framesPerSecond:13}],
            ['route',{type:'transport',selectedCandidatePairId:'pair'}],
            ['pair',{type:'candidate-pair',currentRoundTripTime:.072,availableOutgoingBitrate:714_773}]
        ]);
    }});
    t.mock.timers.tick(1050);
    await flush();
    assert.equal(media.plan.target.width,768);
    t.mock.timers.tick(1200);
    await flush();
    assert.equal(calls,1);
});

test('the resize ceiling expires promptly and only on the active automatic sender',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    for(const action of ['normal','ended','closed','manual','replace']) {
        const {media,video,sender,updates,peer}=publisher('capture',true);
        try {
            Object.assign(sender,{track:null});
            const get=sender.getParameters;
            sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/AV1'}]});
            await media.publish(video);
            Object.assign(peer,{getStats:async()=>new Map<string,object>([
                ['codec',{mimeType:'video/AV1'}],
                ['out',{type:'outbound-rtp',kind:'video',codecId:'codec',framesPerSecond:29}],
                ['route',{type:'transport',selectedCandidatePairId:'pair'}],
                ['pair',{currentRoundTripTime:.06,availableOutgoingBitrate:1_900_000}]
            ])});
            t.mock.timers.tick(1001);
            await flush();
            assert.equal(updates.at(-1)?.maxBitrate,360_000);
            if(action==='manual') media.select('sharp');
            if(action==='replace') await media.publish({...video} as MediaStreamTrack);
            if(action==='closed') media.close();
            if(action==='ended') Object.assign(video,{readyState:'ended'});
            await flush();
            const count=updates.length;
            t.mock.timers.tick(500);
            await flush();
            assert.equal(updates.length,count+Number(action==='normal'),action);
            if(action==='normal') assert.equal(updates.at(-1)?.maxBitrate,1_400_000);
        } finally { media.close(); }
    }
});

test('the optional early sample is bound to the current automatic AV1 preview',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    for(const action of ['close','end','replace','manual','control','direct','fallback','reported']) {
        const {media,peer,sender,video,open}=publisher('capture',action!=='direct');
        try {
            Object.assign(sender,{track:null});
            const get=sender.getParameters;
            const codec=action==='fallback'?'video/VP8':'video/AV1';
            sender.getParameters=()=>({...get(),codecs:[{mimeType:codec}]});
            if(action!=='control') await media.publish(video);
            if(action==='reported') {
                Object.assign(peer,{getStats:async()=>new Map([['out',{
                    type:'outbound-rtp',kind:'video',timestamp:335,bytesSent:35_000,id:'video'
                }]])});
                open();
                await flush();
            }
            let calls=0;
            Object.assign(peer,{getStats:async()=>{calls++;return new Map();}});
            if(action==='close') media.close();
            if(action==='end') Object.assign(video,{readyState:'ended'});
            if(action==='replace') await media.publish({...video} as MediaStreamTrack);
            if(action==='manual') media.select('smooth');
            await flush();
            t.mock.timers.tick(1500);
            await flush();
            assert.equal(calls,0,action);
        } finally { media.close(); }
    }
});

test('a throttled automatic AV1 preview limits bursts on X11 wake until the next active heartbeat',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    let now=1;
    t.mock.method(performance,'now',()=>now);
    for(const mode of ['av1','compact','manual','local','vp8','replacement','windows']) {
        const {media,video,sender,updates,open,peer}=publisher(mode==='windows'?'sender':'capture',mode!=='local');
        try {
            Object.assign(sender,{track:null});
            const get=sender.getParameters;
            sender.getParameters=()=>({...get(),codecs:[{mimeType:mode==='vp8'?'video/VP8':'video/AV1'}]});
            open();
            await flush();
            if(mode==='manual') media.select('smooth');
            await media.publish(video);
            if(['av1','replacement','windows'].includes(mode)) {
                Object.assign(peer,{getStats:async()=>new Map<string,object>([
                    ['codec',{mimeType:'video/AV1'}],
                    ['out',{type:'outbound-rtp',kind:'video',codecId:'codec',framesPerSecond:29}],
                    ['route',{type:'transport',selectedCandidatePairId:'pair'}],
                    ['pair',{currentRoundTripTime:.06,availableOutgoingBitrate:2_055_000}]
                ])});
                t.mock.timers.tick(1010);
                await flush();
                assert.equal(updates.at(-1)?.maxBitrate,360_000);
                t.mock.timers.tick(2000);
                await flush();
                assert.equal(updates.at(-1)?.maxBitrate,1_400_000);
            }
            const before=updates.at(-1)?.maxBitrate;
            if(mode==='compact') assert.equal(before,950_000);
            media.screenIdle(true);
            await flush();
            assert.equal(updates.at(-1)?.maxBitrate,['av1','replacement'].includes(mode)?1_000_000:before,mode);
            media.wakeCapture();
            media.screenIdle(false);
            if(mode==='replacement') await media.publish({...video} as MediaStreamTrack);
            await flush();
            assert.equal(updates.at(-1)?.maxBitrate,mode==='av1'?1_000_000:before,mode);
            now+=3100;
            t.mock.timers.tick(3010);
            await flush();
            assert.equal(updates.at(-1)?.maxBitrate,before,mode+' restored');
        } finally { media.close(); }
    }
});

test('a replacement track cannot inherit historical queue pressure on the same sender',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,peer,sender,video,open}=publisher('capture',true);
    t.after(()=>media.close());
    Object.assign(sender,{track:null});
    const get=sender.getParameters;
    sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/AV1'}]});
    open();
    await flush();
    await media.publish(video);
    media.plan.observe({codec:'AV1',latency:72,available:1_918_000,fps:29});
    assert.equal(media.plan.target.width,1280);
    await media.publish({...video} as MediaStreamTrack);
    Object.assign(peer,{getStats:async()=>new Map<string,object>([
        ['codec',{mimeType:'video/AV1'}],
        ['video',{type:'outbound-rtp',id:'v',kind:'video',timestamp:3000,codecId:'codec',
            bytesSent:870_433,framesEncoded:35,framesPerSecond:12,packetsSent:931,
            retransmittedPacketsSent:109,totalPacketSendDelay:47.18}],
        ['route',{type:'transport',selectedCandidatePairId:'pair'}],
        ['pair',{type:'candidate-pair',currentRoundTripTime:.072,availableOutgoingBitrate:874_652}]
    ])});
    t.mock.timers.tick(3000);
    await flush();
    assert.equal(media.plan.target.width,1280);
});

test('a slow startup report cannot roll back a newer heartbeat',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    const {media,peer,sender,video,open}=publisher('capture',true);
    t.after(()=>media.close());
    Object.assign(sender,{track:null});
    const get=sender.getParameters;
    sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/AV1'}]});
    open();
    await flush();
    await media.publish(video);
    const observed:number[]=[];
    t.mock.method(media.plan,'observe',(value:{latency:number})=>{observed.push(value.latency);return false;});
    let release!:()=>void;
    const waiting=new Promise<void>(resolve=>{release=resolve;});
    let n=0;
    Object.assign(peer,{getStats:async()=>{
        const early=++n===1;
        if(early) await waiting;
        return new Map<string,object>([
            ['route',{type:'transport',selectedCandidatePairId:'pair'}],
            ['pair',{type:'candidate-pair',currentRoundTripTime:early ? .270 : .082}]
        ]);
    }});
    t.mock.timers.tick(1050);
    await flush();
    t.mock.timers.tick(2000);
    await flush();
    release();
    await flush();
    assert.equal(n,2);
    assert.deepEqual(observed,[82]);
});

test('the first video report can raise the negotiated AV1 preview before the next heartbeat',async t=>{
    t.mock.timers.enable({apis:['setInterval','setTimeout']});
    for(const [available,fps,expected] of [
        [794_000,5,768],[950_000,29,768],[1_460_000,29,768],[1_995_000,0,768],
        [1_995_000,29,1280],[2_250_000,5,1280]
    ]) {
        const {media,peer,sender,updates,video}=publisher('capture',true);
        try {
            Object.assign(sender,{track:null});
            const get=sender.getParameters;
            sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/AV1'}]});
            await media.publish(video);
            assert.equal(updates[0].scaleResolutionDownBy,2560/768);
            Object.assign(peer,{getStats:async()=>new Map<string,object>([
                ['codec',{mimeType:'video/AV1'}],
                ['video',{type:'outbound-rtp',id:'v',kind:'video',timestamp:1000,
                    codecId:'codec',bytesSent:112_000,framesEncoded:fps,framesPerSecond:fps}],
                ['route',{type:'transport',selectedCandidatePairId:'pair'}],
                ['pair',{type:'candidate-pair',currentRoundTripTime:.072,availableOutgoingBitrate:available}]
            ])});
            t.mock.timers.tick(1005);
            await flush();
            assert.equal(updates.at(-1)?.scaleResolutionDownBy,2560/expected);
        } finally { media.close(); }
    }
});

test('a fresh local RTT on the selected pair can avoid resizing AV1 just after the first frame',async t=>{
    let now=10;
    t.mock.method(performance,'now',()=>now);
    const cases=[
        ['AV1',0,2,true,0,true],
        ['av1',.002,2,true,40,true],
        ['AV1',.003,2,true,0,false],
        ['AV1',.005,2,true,0,false],
        ['VP8',.001,2,true,0,false],
        ['H264',.001,2,true,0,false],
        ['AV1',.04,5,true,0,false],
        ['AV1',undefined,2,true,0,false],
        ['AV1',-.001,2,true,0,false],
        ['AV1',.001,0,true,0,false],
        ['AV1',.001,undefined,true,0,false],
        ['AV1',.001,2,false,0,false],
        ['AV1',.001,2,true,1500,false]
    ] as const;
    for(const [codec,rtt,acks,selected,age,local] of cases) {
        const {media,peer,sender,updates,video,open}=publisher('capture',true);
        try {
            Object.assign(sender,{track:null});
            const get=sender.getParameters;
            sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/'+codec}]});
            let reports=0;
            Object.assign(peer,{getStats:async()=>{
                reports++;
                return new Map<string,unknown>([
                    ['pair',{type:'candidate-pair',currentRoundTripTime:rtt,responsesReceived:acks}],
                    ['route',{type:'transport',selectedCandidatePairId:selected?'pair':'missing'}]
                ]);
            }});
            open();
            await flush();
            now+=age;
            await media.publish(video);
            assert.equal(reports,1,'use only the existing startup report');
            const compact=codec.toUpperCase()==='AV1' && !local;
            assert.equal(updates[0].scaleResolutionDownBy,local?4/3:compact?2560/768:2,codec+' at '+rtt);
            assert.equal(updates[0].maxBitrate,local?4_000_000:compact?950_000:1_400_000);
        } finally { media.close(); }
    }
});

test('the first remote frame uses a limited target before the track is attached',async t=>{
    const {media,video,sender,updates}=publisher('capture',true);
    t.after(()=>media.close());
    Object.assign(sender,{track:null});
    const replace=sender.replaceTrack;
    sender.replaceTrack=async track=>{
        assert.equal(updates.at(-1)?.scaleResolutionDownBy,2);
        assert.equal(updates.at(-1)?.maxBitrate,1_400_000);
        await replace(track);
    };
    await media.publish(video);
    assert.equal(updates.length,1);
});

test('ending a session during a pending initial limit prevents attaching its track',async()=>{
    const {media,video,sender}=publisher('sender',true);
    Object.assign(sender,{track:null});
    let release=()=>{},attached=false;
    sender.setParameters=()=>new Promise<void>(resolve=>{release=resolve;});
    sender.replaceTrack=async()=>{attached=true;};
    const pending=media.publish(video);
    media.close();
    release();
    await pending.catch(()=>{});
    assert.equal(attached,false);
});

test('only the negotiated AV1 sender opts in to two temporal layers and retains a configured mode',async t=>{
    for(const [codec,mode,expected] of [
        ['AV1',undefined,'L1T2'],['av1',undefined,'L1T2'],['AV1','L1T3','L1T3'],
        ['VP8',undefined,undefined],['H264',undefined,undefined]
    ] as const) {
        const {media,video,sender,updates}=publisher('sender',true);
        t.after(()=>media.close());
        Object.assign(sender,{track:null});
        const get=sender.getParameters;
        sender.getParameters=()=>({...get(),codecs:[{mimeType:'video/'+codec},{mimeType:'video/AV1'}],
            encodings:[{scalabilityMode:mode,...get().encodings[0]}]});
        await media.publish(video);
        const first=updates[0] as RTCRtpEncodingParameters & {scalabilityMode?:string};
        assert.equal(first.scalabilityMode,expected,codec);
        assert.equal(first.maxBitrate,codec.toUpperCase()==='AV1'?950_000:1_400_000);
    }
});

test('retry the bitrate on a fresh transaction when a runtime cannot supply AV1 temporal layers',async t=>{
    const {media,video,sender,updates}=publisher('capture',true);
    t.after(()=>media.close());
    Object.assign(sender,{track:null});
    let read=0,rejected=0;
    const get=sender.getParameters,set=sender.setParameters;
    sender.getParameters=()=>({...get(),transactionId:String(++read),codecs:[{mimeType:'video/AV1'}]});
    sender.setParameters=async p=>{
        if('scalabilityMode' in p.encodings[0]) {
            rejected++;
            throw Error('unsupported');
        }
        assert.notEqual(p.transactionId,'1');
        await set(p);
    };
    await media.publish(video);
    assert.equal(rejected,1);
    assert.equal(updates.at(-1)?.maxBitrate,950_000);
    media.select('balanced');
    await flush();
    assert.equal(updates.at(-1)?.maxBitrate,4_000_000);
    assert.equal(rejected,1);
});
