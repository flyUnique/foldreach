const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const path = require('node:path');
const {once} = require('node:events');
const {randomBytes} = require('node:crypto');
const {BookStore} = require('../src/book.cjs');
const {Network,Frames,lan,server} = require('../src/network.cjs');
const id = () => randomBytes(16).toString('hex');

test('a synthetic remote click requires an armed scene and releases a partially dispatched press',async()=>{
    const {clickForPage}=require('./resources.cjs');
    const log=[];
    const mouse={down:async()=>log.push('down'),up:async()=>log.push('up')};
    const clock=()=>{log.push('start');return 1005;};
    await assert.rejects(clickForPage(async()=>undefined,mouse,clock),/armed/);
    assert.deepEqual(log,[]);
    const arm=async()=>{log.push('ready');return 'armed';};
    assert.equal(await clickForPage(arm,mouse,clock),1005);
    assert.deepEqual(log,['ready','start','down','up']);
    log.length=0;
    await assert.rejects(clickForPage(arm,{...mouse,down:async()=>{throw Error('interrupted');}},clock),/interrupted/);
    assert.deepEqual(log,['ready','start','up']);
});

test('click-to-display includes the input trip and never fills in a missed page',()=>{
    const {clickTiming}=require('./resources.cjs');
    assert.deepEqual(clickTiming([1000,5000,9000],[1051,5061,9072],[158.76,null,121.35]),
        {input_to_submit_ms:[51,61,72],input_to_display_ms:[209.76,null,193.35]});
    assert.throws(()=>clickTiming([1100],[1051],[200]));
    assert.throws(()=>clickTiming([1100,2200],[1200,2300],[105]));
});

test('an on-screen synthetic page number outranks a stale or missing capture estimate',()=>{
    const {layoutTiming}=require('./resources.cjs');
    const frames=[
        {expectedDisplayTime:810,marker:1},
        {captureTime:1000,expectedDisplayTime:1010,marker:0},
        {captureTime:1020,expectedDisplayTime:1030,marker:null},
        {captureTime:970,expectedDisplayTime:1140,marker:1},
        {captureTime:3030,expectedDisplayTime:3100,marker:1},
        {captureTime:3050,expectedDisplayTime:5050,marker:2},
        {expectedDisplayTime:5102,marker:3}
    ];
    const stamps=[11000,13000,15000];
    assert.deepEqual(layoutTiming(stamps,frames,10000,true),
        {count:3,missing:1,first_frame_ms:[140,null,102]});
    assert.deepEqual(layoutTiming(stamps,frames,10000).first_frame_ms,[10,100,null]);
});

test('page timing ignores late frames from the old scene and never fills a gap from the next one',()=>{
    const {layoutTiming}=require('./resources.cjs');
    // Timestamps in the renderer are relative to its time origin.
    const frames=[
        {captureTime:900, expectedDisplayTime:1015},
        {captureTime:1001, expectedDisplayTime:1075},
        {captureTime:1004, expectedDisplayTime:1100},
        {captureTime:null, expectedDisplayTime:3100},
        {captureTime:3001, expectedDisplayTime:5050},
        {captureTime:5010, expectedDisplayTime:5230}
    ];
    const stamps=[11000,13000,15000];
    assert.deepEqual(layoutTiming(stamps,frames,10000),{count:3,missing:1,first_frame_ms:[75,null,230]});
    assert.deepEqual(layoutTiming(stamps,[],10000),{count:3,missing:3,first_frame_ms:[null,null,null]});
    assert.throws(()=>layoutTiming([19000,17000],frames,10000));
});

test('resource windows use elapsed CPU, retain high water marks and reject resets',()=>{
    const {summarize}=require('./resources.cjs');
    const samples=[
        {time:1000,seconds:8,pss:10.5,processes:7,fds:245},
        {time:2000,seconds:10,pss:29,processes:10,fds:321},
        {time:5000,seconds:13,pss:11.2,processes:8,fds:231}
    ];
    assert.deepEqual(summarize(samples),{
        cpu_percent:125,pss_mib:11.2,peak_pss_mib:29,processes:8,fds:245
    });
    assert.throws(()=>summarize([samples[0],samples[0]]),/clock/);
    assert.throws(()=>summarize([samples[0],{...samples[2],seconds:7}]),/counter/);
});

function syntheticReader(marked=true) {
    const {recordFrames}=require('./resources.cjs');
    let tick,closed=0,serial=0;
    const pending=[];
    const video={
        videoWidth:1280,videoHeight:720,
        requestVideoFrameCallback(cb){ tick=cb; return ++serial; },
        cancelVideoFrameCallback(n){ assert.equal(n,serial); tick=null; }
    };
    class Frame {
        format='I420';
        visibleRect={x:4,y:8,width:1280,height:720};
        allocationSize({rect}) {
            assert.deepEqual(rect,{x:4,y:18,width:160,height:2});
            return 512;
        }
        copyTo(bytes) {
            return new Promise((resolve,reject)=>pending.push(code=>{
                if(code<0) return reject(Error('read error'));
                const offset=12;
                for(let i=0;i<8;i++) bytes[offset+10+i*20]=code&(1<<i)?235:16;
                resolve([{offset,stride:160}]);
            }));
        }
        close(){ closed++; }
    }
    const done=recordFrames({duration:0,marked},video,Frame);
    return {done,pending,show(t){tick(0,{expectedDisplayTime:t});},get closed(){return closed;},get stopped(){return !tick;}};
}

test('a synthetic page sample reads only two lines, keeps display order and releases its frames',async()=>{
    const r=syntheticReader();
    r.show(20);
    r.show(40);
    r.show(60);
    r.pending[1](0xd2);
    r.pending[2](0x02);
    r.pending[0](0xe1);
    const {frames}=await r.done;
    assert.deepEqual(frames.map(x=>x.marker),[1,2,undefined]);
    assert.deepEqual(frames.map(x=>x.expectedDisplayTime),[20,40,60]);
    assert.equal(r.closed,3);
    assert.ok(r.stopped);
});

test('page observation limits pending copies and fails a broken read instead of reporting a missing page',async()=>{
    for(const failure of ['backlog','copy']) {
        const r=syntheticReader();
        for(let t=0;t<(failure==='backlog'?6:2);t++) r.show(t);
        assert.equal(r.pending.length,failure==='backlog'?3:2);
        for(const copy of r.pending) copy(failure==='backlog'?0xe1:-1);
        await assert.rejects(r.done,/synthetic marker/);
        assert.equal(r.closed,r.pending.length);
        assert.ok(r.stopped);
    }
    const r=syntheticReader(false);
    r.show(20);
    await r.done;
    assert.equal(r.pending.length,0);
    assert.ok(r.stopped);
});

test('the full-session observer counts frame gaps across scenes and releases its callback',()=>{
    const {observePresentations,summarizeGaps}=require('./resources.cjs');
    let cb,serial=0,disposed=0;
    const video={
        requestVideoFrameCallback(handler){ cb=handler; return ++serial; },
        cancelVideoFrameCallback(token){ assert.equal(token,serial); cb=undefined; disposed++; }
    };
    const monitor=observePresentations(video);
    for(const ms of [0,200,450,1300,1310]) cb(0,{expectedDisplayTime:ms});
    const times=monitor.stop();
    assert.equal(cb,undefined);
    assert.equal(disposed,1);
    assert.deepEqual(times,[0,200,450,1300,1310]);
    assert.deepEqual(summarizeGaps(times),{max_frame_gap_ms:850,long_gaps:2,long_gap_ms:1100});
    monitor.stop();
    assert.equal(disposed,1);
});

test('long presentation intervals survive content changes and missing frame clocks',()=>{
    const {summarizeFrames}=require('./resources.cjs');
    const values=[80,280,480,729,979,1501,null,2010,2000,NaN,2310];
    const timing=summarizeFrames(values.map(expectedDisplayTime=>({expectedDisplayTime})));
    assert.equal(timing.long_gaps,2);
    assert.equal(timing.long_gap_ms,772);
    assert.equal(timing.max_frame_gap_ms,522);
    assert.equal(timing.capture_to_display,null);
});

test('video measurements separate estimated frame age, receive delay and gaps',()=>{
    const {summarizeFrames}=require('./resources.cjs');
    const frames=Array.from({length:20},(_,i)=>{
        const expectedDisplayTime=500+i*33;
        return {expectedDisplayTime,captureTime:expectedDisplayTime-i-1};
    });
    frames.push({expectedDisplayTime:1500,receiveTime:1496.2});
    assert.deepEqual(summarizeFrames(frames),{
        frames:21,max_frame_gap_ms:373,long_gaps:1,long_gap_ms:373,
        capture_to_display:{samples:20,median_ms:10,p95_ms:19,peak_ms:20,over_250_ms:0},
        receive_to_display:{samples:1,median_ms:3.8,p95_ms:3.8,peak_ms:3.8,over_250_ms:0}
    });
    const delayed=summarizeFrames([{expectedDisplayTime:503,captureTime:3},...frames]);
    assert.equal(delayed.capture_to_display.peak_ms,500);
    assert.equal(delayed.capture_to_display.over_250_ms,1);
    assert.deepEqual(summarizeFrames([{expectedDisplayTime:12,captureTime:null}]),{
        frames:1,max_frame_gap_ms:null,long_gaps:0,long_gap_ms:0,capture_to_display:null,receive_to_display:null
    });
});

test('continuous video counters include transitions and ignore reset streams',()=>{
    const {continuity}=require('./resources.cjs');
    const first={id:'a',time:200,frames:12,freezes:2,frozen:1.3,loss:12};
    const next={id:'a',time:1200,frames:32,freezes:3,frozen:1.925,loss:13};
    assert.deepEqual(continuity(first,next),{seconds:1,decoded:20,freezes:1,frozen_ms:625,lost:1});
    assert.equal(continuity(first,{...next,id:'b'}),null);
    assert.equal(continuity(next,first),null);
    assert.equal(continuity(first,{...next,freezes:1}),null);
    assert.equal(continuity(first,{...next,frozen:undefined}),null);
});

test('book keeps damaged data, refuses stale writes and protects files',t => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(),'fr-test-'));
    t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
    const keyring = {isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'gnome_libsecret',
        encryptString:value=>Buffer.from(value),decryptString:b=>b.toString()};
    const book = new BookStore(dir,keyring);
    const text = JSON.stringify({version:1,revision:1,seed:randomBytes(32).toString('base64'),peers:[],paused:false});
    assert.equal(book.read(),null);
    book.write(text,0);
    assert.ok(book.read()===text);
    assert.throws(()=>book.write(text,0));
    if (process.platform!=='win32') {
        assert.equal(fs.statSync(book.file).mode&0o777,0o600);
        assert.equal(fs.statSync(path.dirname(book.file)).mode&0o777,0o700);
    }
    fs.writeFileSync(book.file,'newer');
    assert.throws(()=>book.read());
    assert.throws(()=>book.write(text,0));
    assert.equal(fs.readFileSync(book.file,'utf8'),'newer');
});

test('restoration is restricted to a pristine store, paused and free of grants',t=>{
    const root=fs.mkdtempSync(path.join(os.tmpdir(),'fr-restore-'));
    t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
    const store=new BookStore(root,{isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'gnome_libsecret',
        encryptString:value=>Buffer.from(value),decryptString:b=>b.toString()});
    const seed=()=>randomBytes(32).toString('base64');
    const init={version:2,revision:1,seed:seed(),peers:[],history:[],paused:false};
    const next={...init,revision:2,seed:seed(),paused:true,peers:[{key:seed(),name:'memo'}]};
    store.write(JSON.stringify(init),0);
    for(const patch of [{paused:false},{peers:[{key:seed(),grant:{access:'control'}}]},
        {version:1},{history:[{}]},{connectedHosts:[{}]},{nativeHosts:[{}]},{seed:next.seed+'!'}]) {
        assert.throws(()=>store.write(JSON.stringify({...next,...patch}),1));
        assert.ok(store.read()===JSON.stringify(init));
    }
    store.write(JSON.stringify(next),1);
    assert.throws(()=>store.write(JSON.stringify({...next,seed:seed(),revision:3}),2));
    assert.ok(store.read()===JSON.stringify(next));
});

test('legacy book migrates to SQLite, remains intact and supports rollback',t=>{
    const root=fs.mkdtempSync(path.join(os.tmpdir(),'fr-migrate-'));
    t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
    const keyring={isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'gnome_libsecret',
        encryptString:value=>Buffer.from(value),decryptString:b=>b.toString()};
    const store=new BookStore(root,keyring);
    const text=JSON.stringify({version:2,revision:4,seed:randomBytes(32).toString('base64'),peers:[],history:[],paused:false});
    fs.mkdirSync(path.dirname(store.legacyFile),{recursive:true,mode:0o700});
    fs.writeFileSync(store.legacyFile,Buffer.concat([Buffer.from('FRD1E:'),Buffer.from(text)]),{mode:0o600});
    assert.equal(store.read(),text);
    assert.ok(fs.existsSync(store.file));
    assert.equal(fs.readFileSync(store.legacyFile).subarray(0,6).toString(),'FRD1E:');
    assert.equal(store.rollbackToLegacy(),text);
    assert.ok(fs.readdirSync(path.dirname(store.file)).some(name=>name.startsWith('prior-')&&name.endsWith('.db')));
});

test('SQLite book survives competing writers and a file backup restore',t=>{
    const root=fs.mkdtempSync(path.join(os.tmpdir(),'fr-concurrent-'));
    t.after(()=>fs.rmSync(root,{recursive:true,force:true}));
    const keyring={isEncryptionAvailable:()=>true,getSelectedStorageBackend:()=> 'gnome_libsecret',
        encryptString:value=>Buffer.from(value),decryptString:b=>b.toString()};
    const seed=randomBytes(32).toString('base64');
    const first=new BookStore(root,keyring);
    const initial=JSON.stringify({version:2,revision:1,seed,peers:[],history:[],paused:false});
    first.write(initial,0);
    const next=JSON.stringify({...JSON.parse(initial),revision:2,paused:true});
    const results=[new BookStore(root,keyring),new BookStore(root,keyring),new BookStore(root,keyring)].map(store=>{
        try { store.write(next,1); return true; } catch (_) { return false; }
    });
    assert.equal(results.filter(Boolean).length,1);
    assert.equal(JSON.parse(first.read()).revision,2);
    const backup=path.join(root,'book-backup.db');
    fs.copyFileSync(first.file,backup);
    fs.rmSync(first.file);
    fs.copyFileSync(backup,first.file);
    assert.equal(JSON.parse(first.read()).revision,2);
});

test('rejects malformed, oversized and non-private targets and reassembles fragmented TCP frames',() => {
    for (const host of ['127.0.0.1','8.8.8.8','100.128.0.1','192.168.1.999','192.168.1.01','::1','10.0.0.3:22']) {
        assert.equal(lan(host),false);
    }
    assert.equal(lan('100.112.0.1'),true);
    assert.equal(server('desk.example.com'),true);
    assert.equal(server('10.0.0.1'),false);
    const out=[];
    const frames = new Frames(data=>out.push(data.length));
    frames.feed(Buffer.from([0,0]));
    frames.feed(Buffer.from([0,3,1,2]));
    frames.feed(Buffer.from([3,0,0,0,1,1]));
    assert.deepEqual(out,[3,1]);
    assert.throws(()=>frames.feed(Buffer.from([0,4,0,1])));
});

test('only accepted LAN connections outlive listener shutdown',async t => {
    const emitter = new (require('node:events').EventEmitter)();
    const network = new Network((topic,value) => emitter.emit(topic,value),{addresses:()=>['10.1.2.3'],
        listener:({host})=>({host:host==='10.1.2.3'?'127.0.0.1':host,port:0})});
    t.after(()=>network.shutdown());
    const listener=id();
    await assert.rejects(network.listen({listener,address:'10.3.3.3'}));
    await network.listen({listener,address:'10.1.2.3'});
    const pending = once(emitter,'listen:'+listener);
    const client = net.connect(network.listeners.get(listener).address().port,'127.0.0.1');
    t.after(()=>client.destroy());
    const [socket] = await pending;
    const frame = once(emitter,'wire:'+socket);
    client.write(Buffer.from([0,0,0,1,1]));
    network.accept({socket});
    network.unlisten({listener});
    assert.deepEqual(await frame,['AQ==']);
    const received = once(client,'data');
    await network.write({socket,data:'Ag=='});
    assert.deepEqual((await received)[0],Buffer.from([0,0,0,1,2]));
    const lost = once(emitter,'wire:'+socket);
    client.end();
    assert.deepEqual(await lost,[null]);
    assert.equal(network.sockets.size,0);
});

const {Capture} = require('../src/capture.cjs');
test('a capture ticket can be used once and cannot activate while locked or deliver input when view only',async()=>{
    let unlocked = true;
    const lost=[];
    let queries = 0;
    const capture=new Capture({
        status:()=>({unlocked,canControl:true}),
        display:()=>({id:4,size:{width:640,height:480}}),
        sources:async()=>{queries++;return [{display_id:'4',id:'screen:4'}];},
        failed:s=>lost.push(s)
    });
    const session=id();
    capture.prepare({session,control:false});
    assert.equal(queries,0);
    await capture.capture({session});
    assert.equal(capture.source().id,'screen:4');
    assert.throws(()=>capture.source());
    await capture.activate({session});
    assert.throws(()=>capture.input({session,input:{}}));
    capture.stop({session:id()});
    assert.equal(capture.active.session,session);
    unlocked=false;
    capture.sync();
    assert.deepEqual(lost,[session]);
    assert.throws(()=>capture.prepare({session,control:true}));
});
test('only an active single X11 source can pace the current capture, even for view-only',async()=>{
    const messages=[],observers=[];
    let stopped=0,portal=false;
    const capture=new Capture({
        status:()=>({unlocked:true,canControl:false,portal}),
        display:()=>({id:4,size:{width:640,height:480}}),
        sources:async()=>[{display_id:'4',id:'screen:4'}],
        observe:change=>{observers.push(change);return ()=>{stopped++;};},
        activity:(ticket,idle)=>messages.push([ticket,idle])
    });
    const open=async session=>{
        capture.prepare({session,control:false});
        await capture.capture({session});
        capture.source();
        await capture.activate({session});
    };
    const a=id(),b=id();
    await open(a);
    assert.equal(observers.length,1);
    observers[0](true);
    assert.throws(()=>capture.input({session:a,input:{}}));
    await capture.stop({session:a});
    assert.equal(stopped,1);
    await open(b);
    observers[0](false);
    observers[1](false);
    assert.deepEqual(messages,[[a,true],[b,false]]);
    await capture.stop({session:b});
    portal=true;
    await open(a);
    assert.equal(observers.length,2);
    await capture.stop({session:a});
    assert.equal(stopped,2);
});
test('late display callback cannot attach to a new session',async()=>{
    let finish;
    const capture=new Capture({status:()=>({unlocked:true,canControl:true}),
        display:()=>({id:1,size:{width:640,height:480}}),
        sources:()=>new Promise(resolve=>{finish=resolve;}),failed:()=>{}});
    const old=id(),next=id();
    capture.prepare({session:old,control:false});
    const task=capture.capture({session:old});
    capture.stop({session:old});
    capture.prepare({session:next,control:false});
    finish([{display_id:'1'}]);
    await assert.rejects(task);
    assert.equal(capture.active.session,next);
    assert.throws(()=>capture.source());
});

test('multi-display is explicit and never falls back to another screen',async()=>{
    const session=id(),lost=[];
    const list=[{id:30,size:{width:1920,height:1080}},{id:9,size:{width:1280,height:720},scaleFactor:1.5}];
    let sources=[{display_id:'30',id:'screen:30'}];
    const capture=new Capture({status:()=>({unlocked:true,canControl:true}),
        display:()=>list[0],displays:()=>list,
        sources:async()=>sources,failed:token=>lost.push(token)});
    assert.throws(()=>capture.prepare({session,control:false,index:1,displays:true}));
    assert.throws(()=>capture.prepare({session,control:true,index:1,displays:false}));
    assert.throws(()=>capture.prepare({session,control:false,audio:true}));
    assert.throws(()=>capture.prepare({session,control:true,index:2,displays:true}));
    let target=capture.prepare({session,control:true,index:1,displays:true,audio:true});
    assert.equal(target.width,1280);
    assert.equal(target.scaleFactor,1.5);
    assert.equal(target.count,2);
    await assert.rejects(capture.capture({session}));
    capture.stop({session});
    sources=[{display_id:'9',id:'screen:9'}];
    target=capture.prepare({session,control:true,index:1,displays:true});
    await capture.capture({session});
    assert.equal(capture.source().id,'screen:9');
    list.pop();
    capture.sync();
    assert.deepEqual(lost,[session]);
    const plain=capture.prepare({session,control:false});
    assert.equal(plain.count,1);
    await assert.rejects(capture.sound({session,enabled:true}));
    capture.stop({session});
});

test('Linux monitor skips sustained digital silence before base64 and preserves split nonzero samples',()=>{
    const {MonitorBlocks}=require('../src/capture.cjs');
    const packets=[];
    const stream=new MonitorBlocks(encoded=>packets.push(Buffer.from(encoded,'base64')));
    for(let i=0;i<120;i++) stream.push(Buffer.alloc(640));
    assert.equal(packets.length,50);
    stream.push(Buffer.alloc(639));
    stream.push(Buffer.of(1));
    assert.equal(packets.at(-1)[639],1);
    for(let i=0;i<9;i++) stream.push(Buffer.alloc(640));
    assert.equal(packets.length,56);
    const delayed=Buffer.alloc(640*15+2,0);
    delayed[640*15-2]=5;
    stream.push(delayed);
    assert.equal(packets.length,57);
    assert.equal(packets.at(-1)[638],5);
    stream.push(Buffer.alloc(638));
    assert.equal(packets.length,58);
});

test('Windows loopback worklet skips only exact digital silence and restarts at the first audible block',()=>{
    const packets=[];
    let processor;
    require('node:vm').runInNewContext(fs.readFileSync(path.join(__dirname,'../src/tap.js'),'utf8'),{
        AudioWorkletProcessor:class {
            constructor(){ this.port={postMessage:bytes=>packets.push(Buffer.from(bytes))}; }
        },
        registerProcessor:(name,Tap)=>{assert.equal(name,'foldreach-output');processor=new Tap();}
    });
    const silence=new Float32Array(128);
    for(let i=0;i<300;i++) assert.equal(processor.process([[silence]]),true);
    assert.equal(packets.length,50);
    const next=new Float32Array(128);
    next[3]=-1/32767;
    processor.process([[next]]);
    for(let i=0;i<30;i++) processor.process([[silence]]);
    assert.equal(packets.length,56);
    assert.equal(packets[50].readInt16LE(6),-1);
});

test('a changing route gets a quiet recovery window before the final layouts',()=>{
    const {weakPhases}=require('./resources.cjs');
    const fixed=weakPhases(false);
    const varying=weakPhases(true);
    assert.deepEqual(fixed.slice(-2),[['scroll',17],['pages',18]]);
    assert.deepEqual(varying.slice(-3),[['scroll',17],['cursor',16],['pages',18]]);
    assert.deepEqual(varying.slice(0,-2),fixed.slice(0,-1));
    assert.ok(varying.reduce((sum,[,seconds])=>sum+seconds,0)<150);
});

test('repeated layouts require the next four-bit marker, including wraparound',()=>{
    const {layoutTiming,weakPhases}=require('./resources.cjs');
    const changes=Array.from({length:24},(_,i)=>2000*(i+1));
    const frames=changes.map((start,i)=>({expectedDisplayTime:start+120,marker:(i+1)&15}));
    frames.splice(16,1);
    frames.splice(15,0,{expectedDisplayTime:changes[15]+50,marker:15});
    const delays=changes.map((_,i)=>i===16?null:120);
    assert.deepEqual(layoutTiming(changes,frames,0,true),{count:24,missing:1,first_frame_ms:delays});
    assert.deepEqual(weakPhases(false,true),[['scroll',10],['fast',16],['scroll',8],['pages',50]]);
    assert.throws(()=>weakPhases(true,true));
});

test('a page after rest waits for a capped track and keeps its original page number',async()=>{
    const {turnFromIdle}=require('./resources.cjs');
    const seen=[],gaps=[];
    const flip=async step=>{seen.push(step);return 'layout '+(5000+step*4000);};
    const noop=async ms=>gaps.push(ms);
    assert.equal(await turnFromIdle(3,async()=>5,flip,noop),17000);
    assert.deepEqual(seen,[3]);
    assert.ok(gaps[0]>=3800 && gaps[0]<=4200);
    await assert.rejects(turnFromIdle(4,async()=>30,flip,noop),/idle frame rate/);
    assert.deepEqual(seen,[3]);
    await assert.rejects(turnFromIdle(4,async()=>5,async()=>undefined,noop),/layout timestamp/);
    await assert.rejects(turnFromIdle(4,async()=>5,async()=>'layout 0',noop),/layout timestamp/);
});
