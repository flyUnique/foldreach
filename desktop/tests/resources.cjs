'use strict';
// Isolated Xvfb pair only. Export counters, timings and synthetic page numbers, never imagery.
const assert=require('node:assert/strict');
const {execFileSync,spawn}=require('node:child_process');
const {createInterface}=require('node:readline');
const {setTimeout:delay}=require('node:timers/promises');
const {once}=require('node:events');
const fs=require('node:fs');
const read=path=>fs.readFileSync(path,'utf8').trim();
const soak=process.env.FOLDREACH_SOAK_TEST==='1';
const benchmark=process.env.FOLDREACH_VIDEO_TEST;
const fromIdle=process.env.FOLDREACH_FROM_IDLE==='1';
const fromClick=process.env.FOLDREACH_FROM_CLICK==='1';
const repeatPages=process.env.FOLDREACH_REPEAT_PAGES==='1';
let ticks;
const button=(page,name)=>page.getByRole('button',{name,exact:true});
const median=numbers=>numbers.sort((a,b)=>a-b)[Math.floor(numbers.length/2)];
const round=value=>Math.round(value*100)/100;

function sample(side) {
    ticks??=Number(execFileSync('getconf',['CLK_TCK'],{encoding:'utf8'}));
    const root=read('/tmp/'+side+'/app.pid');
    assert.ok(/^\d+$/.test(root) && read('/proc/'+root+'/comm')==='foldreach');
    const stats=new Map(),kids=new Map();
    for(const pid of fs.readdirSync('/proc').filter(name=>/^\d+$/.test(name))) {
        try {
            const stat=read('/proc/'+pid+'/stat').split(') ').at(-1).split(' ');
            stats.set(pid,stat.slice(11,15).reduce((sum,v)=>sum+Number(v),0));
            if(!kids.has(stat[1])) kids.set(stat[1],[]);
            kids.get(stat[1]).push(pid);
        } catch(error) { if(error.code!=='ENOENT' && error.code!=='ESRCH') throw error; }
    }
    const tree=[root];
    let memory=0,cpu=0,fds=0;
    for(const pid of tree) {
        tree.push(...kids.get(pid)||[]);
        memory+=Number(read('/proc/'+pid+'/smaps_rollup').match(/^Pss:\s+(\d+) kB$/m)[1]);
        cpu+=stats.get(pid);
        fds+=fs.readdirSync('/proc/'+pid+'/fd').length;
    }
    assert.ok(memory>0 && Number.isFinite(cpu));
    return {time:performance.now(),seconds:cpu/ticks,pss:memory/1024,processes:tree.length,fds};
}

function summarize(points) {
    const a=points[0],b=points.at(-1);
    assert.ok(b.time>a.time,'sample clock did not advance');
    assert.ok(b.seconds>=a.seconds,'CPU counter reset');
    const memory=points.map(p=>p.pss);
    return {cpu_percent:round(100000*(b.seconds-a.seconds)/(b.time-a.time)),
        pss_mib:round(median(memory)),peak_pss_mib:round(Math.max(...memory)),
        processes:median(points.map(p=>p.processes)),fds:median(points.map(p=>p.fds))};
}

async function stats(page,type) {
    return page.evaluate(async type=>{
        const report=await window.qaPeer.getStats();
        const video=[...report.values()].find(r=>r.type===type && r.kind==='video');
        if(!video) throw Error('No video statistics');
        const transport=report.get(video.transportId);
        const pair=report.get(transport?.selectedCandidatePairId);
        const sender=type==='outbound-rtp' && window.qaPeer.getSenders().find(s=>s.track?.kind==='video');
        return {id:video.id,time:video.timestamp,frames:video.framesEncoded??video.framesDecoded,
            available:pair?.availableOutgoingBitrate,cap:sender?.getParameters?.().encodings?.[0]?.maxBitrate,
            freezes:video.freezeCount,frozen:video.totalFreezesDuration,
            width:video.frameWidth,height:video.frameHeight,bytes:video.bytesSent,
            codec:report.get(video.codecId)?.mimeType,loss:video.packetsLost,
            packets:video.packetsSent,sendDelay:video.totalPacketSendDelay};
    },type);
}

// A decoder can keep up on average while showing frames captured a second ago.
// Use frame metadata for both warmup and steady-state latency.
function summarizeFrames(frames) {
    function delayStats(field) {
        const list=frames.filter(f=>Number.isFinite(f.expectedDisplayTime) && Number.isFinite(f[field]))
            .map(f=>f.expectedDisplayTime-f[field]).sort((a,b)=>a-b);
        if(!list.length) return null;
        const percentile=q=>Math.round(list[Math.ceil(list.length*q)-1]*10)/10;
        return {samples:list.length,median_ms:percentile(.5),p95_ms:percentile(.95),
            peak_ms:percentile(1),over_250_ms:list.filter(n=>n>=250).length};
    }
    return {frames:frames.length,...summarizeGaps(frames.map(f=>f.expectedDisplayTime)),
        capture_to_display:delayStats('captureTime'),receive_to_display:delayStats('receiveTime')};
}

// A receiver can restart its freeze counters when contentHint changes.
// Count intervals between presentation callbacks independently. The 250 ms
// cutoff is above the expected 200 ms cadence on a still screen.
function summarizeGaps(times) {
    let gap=null,count=0,duration=0;
    for(let i=1;i<times.length;i++) {
        if(!Number.isFinite(times[i]) || !Number.isFinite(times[i-1])) continue;
        const ms=times[i]-times[i-1];
        if(ms<0) continue;
        if(gap===null || ms>gap) gap=ms;
        if(ms>=250) { count++; duration+=ms; }
    }
    return {max_frame_gap_ms:gap===null?null:round(gap),long_gaps:count,long_gap_ms:round(duration)};
}

// This runs in an isolated viewer. Only keep timing numbers across the
// short benchmark, including warmup and the gaps between measurement windows.
function observePresentations(video=document.querySelector('.view video')) {
    const times=[];
    function next(_now,{expectedDisplayTime}) {
        times.push(expectedDisplayTime);
        callback=video.requestVideoFrameCallback(next);
    }
    let callback=video.requestVideoFrameCallback(next);
    return {stop() {
        if(callback!==undefined) video.cancelVideoFrameCallback(callback);
        callback=undefined;
        return times;
    }};
}

// Both endpoints and X11 use one clock. Keep an independent timestamp
// estimate, but only a matching synthetic ID proves that a new layout arrived.
function layoutTiming(changes,frames,origin,marked=false) {
    assert.ok(Number.isFinite(origin));
    const delays=changes.map((start,i)=>{
        assert.ok(Number.isFinite(start) && (!i || changes[i-1]<start));
        const stop=changes[i+1]??start+2000;
        const frame=frames.find(({captureTime,expectedDisplayTime,marker})=>{
            const time=expectedDisplayTime+origin;
            if(!Number.isFinite(expectedDisplayTime) || time<start || time>=stop) return false;
            // Match the four-bit ID only in its own time window, including after wraparound.
            if(marked) return marker===((i+1)&15);
            return Number.isFinite(captureTime) && captureTime+origin>=start && expectedDisplayTime>=captureTime;
        });
        return frame ? round(frame.expectedDisplayTime+origin-start) : null;
    });
    return {count:changes.length,missing:delays.filter(t=>t==null).length,first_frame_ms:delays};
}

// This function runs inside the isolated viewer. Only the synthetic page test
// copies pixels. Keep just two YUV rows per pending marker, never a full canvas.
async function recordFrames({duration,marked},video=document.querySelector('.view video'),Frame=globalThis.VideoFrame) {
    const times=[];
    const pending=new Set();
    let failed=false;
    async function readMarker(frame) {
        if(!video.videoWidth || !video.videoHeight) return;
        const source=new Frame(video);
        try {
            if(!['I420','NV12','I422','I444','I420A'].includes(source.format)) throw Error('Non-planar input');
            // Read the center of each marker cell. Subsampled formats require an even crop.
            const {x,y,width,height}=source.visibleRect;
            const options={rect:{x,y:y+2*Math.floor(height/144),width:2*Math.floor(width/16),height:2}};
            const row=new Uint8Array(source.allocationSize(options));
            const [plane]=await source.copyTo(row,options);
            let code=0;
            for(let bit=0;bit<8;bit++) {
                const value=row[plane.offset+Math.floor((2*bit+1)*width/128)];
                if(value>=175) code|=1<<bit;
                else if(value>80) return;
            }
            const page=code&15;
            if((code>>4)===(page^15)) frame.marker=page;
        } finally {source.close();}
    }
    const next=(_,{expectedDisplayTime,captureTime,receiveTime})=>{
        const frame={expectedDisplayTime,captureTime,receiveTime};
        if(marked && !failed) {
            if(pending.size>=3) failed=true;
            else {
                const task=readMarker(frame).catch(()=>{failed=true;});
                pending.add(task);
                void task.then(()=>pending.delete(task));
            }
        }
        times.push(frame);
        callback=video.requestVideoFrameCallback(next);
    };
    let callback=video.requestVideoFrameCallback(next);
    try {
        await new Promise(resolve=>setTimeout(resolve,duration));
    } finally {
        video.cancelVideoFrameCallback(callback);
        await Promise.all(pending);
    }
    if(failed) throw Error('Unable to inspect synthetic marker');
    return {frames:times,origin:performance.timeOrigin};
}

async function frameTiming(viewer,ms,changes) {
    if(changes) assert.ok(benchmark==='weak' || benchmark==='pages');
    const {frames,origin}=await viewer.evaluate(recordFrames,{duration:ms,marked:!!changes});
    assert.ok(frames.length>0,'no video frames presented');
    const timing=summarizeFrames(frames);
    if(changes) {
        assert.equal(changes.length,repeatPages?24:8,'missing synthetic layout timestamps');
        timing.estimated_layouts=layoutTiming(changes,frames,origin);
        timing.layouts=layoutTiming(changes,frames,origin,true);
        assert.ok(timing.layouts.missing<changes.length,'no synthetic page identifiers reached the viewer');
    }
    return timing;
}

function freezeCount(before,after) {
    return Number.isFinite(before.freezes) && Number.isFinite(after.freezes) && after.freezes>=before.freezes
        ? after.freezes-before.freezes : null;
}

// Include time between phases. Never subtract counters belonging to different streams.
function continuity(before,after) {
    if(!before.id || before.id!==after.id || !(after.time>before.time)) return null;
    const freezes=freezeCount(before,after);
    const decoded=after.frames-before.frames;
    const frozen=after.frozen-before.frozen;
    const lost=after.loss-before.loss;
    if(freezes==null || !Number.isFinite(decoded) || decoded<0 ||
        !Number.isFinite(frozen) || frozen<0 || !Number.isFinite(lost)) return null;
    return {seconds:round((after.time-before.time)/1000),decoded,freezes,frozen_ms:round(1000*frozen),lost};
}

async function resumeTiming(viewer) {
    const before=await stats(viewer,'inbound-rtp');
    const timing=await frameTiming(viewer,4200);
    return {...timing,freezes:freezeCount(before,await stats(viewer,'inbound-rtp'))};
}

async function measure(label,host,viewer,seconds=11,settle=4500,changes) {
    const [,resume]=await Promise.all([delay(settle),label==='balanced-scroll' && resumeTiming(viewer)]);
    if(resume) console.log('RESUME',JSON.stringify(resume));
    const media=()=>host?Promise.all([stats(host,'outbound-rtp'),stats(viewer,'inbound-rtp')]):[];
    const [sent,received]=await media();
    const left=[],right=[];
    async function processes() {
        for(let i=0;i<=seconds;i++) {
            if(i) await delay(1000);
            left.push(sample('left'));
            right.push(sample('right'));
        }
    }
    const [,timing]=await Promise.all([processes(),host && frameTiming(viewer,seconds*1000,changes)]);
    const result={phase:label,host:summarize(left),viewer:summarize(right)};
    if(host) {
        const [out,input]=await media();
        result.width=input.width;
        result.height=input.height;
        result.codec=out.codec;
        result.cap_bps=out.cap;
        if(Number.isFinite(out.available)) result.available_bps=Math.round(out.available);
        if(Number.isFinite(received.loss) && Number.isFinite(input.loss)) result.lost=input.loss-received.loss;
        if(out.packets>sent.packets && out.sendDelay>=sent.sendDelay)
            result.queue_ms_per_packet=round(1000*(out.sendDelay-sent.sendDelay)/(out.packets-sent.packets));
        result.timing=timing;
        result.freezes=freezeCount(received,input);
        if(Number.isFinite(input.frozen) && input.frozen>=received.frozen)
            result.frozen_ms=round(1000*(input.frozen-received.frozen));
        result.decode_fps=round(1000*(input.frames-received.frames)/(input.time-received.time));
        result.video_mbps=round(.008*(out.bytes-sent.bytes)/(out.time-sent.time));
        assert.ok(result.decode_fps>0 && result.video_mbps>=0);
    }
    console.log('SAMPLE',JSON.stringify(result));
    return result;
}

async function start(host,viewer) {
    assert.ok(fs.existsSync('/.dockerenv') && process.getuid()!==0);
    for(const page of [host,viewer]) await page.evaluate(()=>{
        const original=RTCPeerConnection.prototype.setRemoteDescription;
        RTCPeerConnection.prototype.setRemoteDescription=function(...args){
            window.qaPeer=this;
            // Keep only state names and elapsed times, never addresses or descriptions.
            const history=window.qaStages??=[];
            const start=performance.now();
            const record=()=>{
                if(history.length<40)history.push([Math.round(performance.now()-start),this.iceConnectionState,this.connectionState]);
            };
            this.addEventListener('iceconnectionstatechange',record);
            this.addEventListener('connectionstatechange',record);
            return original.apply(this,args);
        };
    });
    await measure('idle',null,null,7);
}

// Keep the bytes inside the test container. Sending a 32 MiB buffer through
// the automation protocol would also measure its serialization and copies.
async function transfer(host,viewer) {
    const pages=[host,viewer];
    for(const page of pages) await button(page,'会话工具').click();
    const left=host.getByRole('dialog'),right=viewer.getByRole('dialog');
    const panel=await host.context().newCDPSession(host);
    const dir=fs.mkdtempSync('/tmp/left/transfer-');
    const path=dir+'/sample.bin';
    const peak={},before={};
    const record=()=>{
        for(const side of ['left','right']) {
            const memory=round(sample(side).pss);
            before[side]??=memory;
            peak[side]=Math.max(peak[side]??0,memory);
        }
    };
    let timer,failed;
    try {
        fs.writeFileSync(path,Buffer.alloc(32*1024*1024,83),{mode:0o600,flag:'wx'});
        const {root}=await panel.send('DOM.getDocument',{depth:0});
        const {nodeId}=await panel.send('DOM.querySelector',{
            nodeId:root.nodeId,selector:'input[aria-label="发送文件"]'
        });
        assert.ok(nodeId);
        await delay(1500);
        for(const page of pages) await page.evaluate(()=>{
            if(!PerformanceObserver.supportedEntryTypes.includes('longtask')) throw Error('Missing long tasks');
            window.longest=0;
            window.taskObserver=new PerformanceObserver(list=>{
                for(const t of list.getEntries()) window.longest=Math.max(window.longest,t.duration);
            });
            window.taskObserver.observe({entryTypes:['longtask']});
        });
        record();
        timer=setInterval(()=>{
            try { record(); } catch(error) { failed=error;clearInterval(timer); }
        },120);
        const start=performance.now();
        await panel.send('DOM.setFileInputFiles',{files:[path],nodeId});
        const accept=button(right,'接收');
        await accept.waitFor({timeout:15000});
        const offered=performance.now();
        await accept.click();
        await button(right,'另存为').waitFor({timeout:45000});
        await left.getByText('已送达',{exact:true}).waitFor();
        const delivered=performance.now();
        record();
        clearInterval(timer);
        if(failed) throw failed;
        await delay(300);
        const result=async(page,side)=>({before_pss_mib:before[side],peak_pss_mib:peak[side],
            max_long_task_ms:await page.evaluate(()=>window.longest)});
        console.log('FILE',JSON.stringify({size_mib:32,prepare_ms:round(offered-start),
            delivery_ms:round(delivered-offered),host:await result(host,'left'),viewer:await result(viewer,'right')}));
        await button(right,'丢弃').click();
        for(const dialog of [left,right]) await button(dialog,'关闭').click();
    } finally {
        clearInterval(timer);
        for(const page of pages) await page.evaluate(()=>window.taskObserver?.disconnect()).catch(()=>{});
        await panel.detach().catch(()=>{});
        fs.rmSync(dir,{recursive:true,force:true});
    }
}

// Span the one-hour TURN credential lifetime. Use the same peer throughout,
// then release it before measuring standby and a new view-only connection.
async function continuous(host,viewer,motion) {
    const participants=[host,viewer];
    for(const page of participants) await page.evaluate(()=>{
        window.qaInitial=new WeakSet([window.qaPeer]);
    });
    const started=performance.now();
    for(let cycle=0;cycle<7;cycle++) {
        for(const scene of ['still','scroll']) {
            await motion(scene);
            for(let minute=0;minute<5;minute++) {
                const s=await measure('sustained-'+scene,host,viewer,56);
                assert.equal(s.width,1920);
                assert.equal(s.height,1080);
                assert.ok(scene==='still'?s.decode_fps<=6:s.decode_fps>6,'unexpected frame pacing');
                for(const page of participants) assert.ok(await page.evaluate(()=>
                    window.qaInitial.has(window.qaPeer) && window.qaPeer.connectionState==='connected'
                ),'original connection no longer active');
            }
        }
        console.log('CYCLE',cycle+1,round((performance.now()-started)/1000));
    }
    assert.ok(performance.now()-started>3600000);
}

async function standby(host,viewer) {
    await button(host,'停止共享').click();
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    for(let i=0;i<10;i++) await measure('standby',null,null,56);
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await button(viewer,'仅查看').first().click();
    await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
    await viewer.getByText(process.env.FOLDREACH_QA_TOKEN?'中继':'直连',{exact:true}).waitFor();
    assert.equal(await button(viewer,'键盘').count(),0);
    for(const page of [host,viewer]) assert.ok(await page.evaluate(()=>
        !window.qaInitial.has(window.qaPeer) && window.qaPeer.connectionState==='connected'));
    const resumed=await measure('reconnected',host,viewer,56);
    assert.ok(resumed.decode_fps<=6,'the visible view-only workbench kept capture active');
    console.log('PASS new view-only session after extended idle');
}

// A full-screen fixture covers the sharing panel. Measure the actual panel
// first, so a ticking clock or animation cannot silently defeat idle capture.
async function workbench(host,viewer) {
    const idle=await measure('workbench',host,viewer,9);
    assert.ok(idle.decode_fps<=6,'the visible sharing panel kept capture active');
    await host.locator('.session time.clock').waitFor();
    await button(host,'会话工具').click();
    const dialog=host.getByRole('dialog');
    const elapsed=dialog.locator('.clock');
    const initial=await elapsed.innerText();
    await host.waitForFunction(value=>document.querySelector('dialog .clock')?.innerText!==value,initial);
    assert.match(await elapsed.innerText(),/^\d+:\d{2}$/);
    await button(dialog,'关闭').click();
}
// On a changed link, keep the desktop quiet after fast scrolling. This
// distinguishes a cautious resize from a sender stuck at its startup cap.
function weakPhases(changing,repeated=false) {
    if(repeated) {
        assert.ok(!changing,'page repetitions need a fixed link');
        return [['scroll',10],['fast',16],['scroll',8],['pages',50]];
    }
    const phases=[['scroll',15],['fast',30],['cursor',17],['fast',22],['scroll',17]];
    if(changing) phases.push(['cursor',16]);
    phases.push(['pages',18]);
    return phases;
}

// Vary the phase relative to the idle frame interval. Check the actual track
// before each page so an already active desktop cannot pass the idle test.
async function turnFromIdle(step,rate,advance,pause=delay) {
    await pause(3900+step*41%200);
    assert.equal(await rate(),5,'expected idle frame rate before page '+step);
    const line=await advance(step);
    assert.ok(typeof line==='string' && /^layout [1-9][0-9]+$/.test(line),'missing layout timestamp');
    return Number(line.slice(7));
}

// Only arm the Xvfb synthetic scene after a confirmed idle interval. Never
// dispatch a test press if the window on the other side is not ready.
async function clickForPage(arm,mouse,clock=Date.now) {
    assert.equal(await arm(),'armed','synthetic display is not armed');
    const start=clock();
    try { await mouse.down(); }
    finally { await mouse.up(); }
    return start;
}

function clickTiming(starts,changes,delays) {
    assert.equal(starts.length,changes.length);
    assert.equal(changes.length,delays.length);
    const elapsed=changes.map((t,i)=>t-starts[i]);
    assert.ok(elapsed.every(ms=>Number.isFinite(ms) && ms>=0),'inconsistent click clock');
    return {input_to_submit_ms:elapsed,
        input_to_display_ms:delays.map((ms,i)=>ms==null?null:round(ms+elapsed[i]))};
}

async function staticPages(host,viewer,child,lines) {
    const changes=[],starts=[];
    if(fromClick) {
        const area=await viewer.locator('.view video').boundingBox();
        assert.ok(area && area.width>0 && area.height>0);
        await viewer.mouse.move(area.x+area.width/2,area.y+area.height/2);
    }
    const rate=()=>host.evaluate(()=>window.qaPeer.getSenders().find(s=>s.track?.kind==='video')?.track.getSettings().frameRate);
    const advance=async()=>{
        if(fromClick) starts.push(await clickForPage(async()=>{
            child.stdin.write('await-click\n');
            return (await lines.next()).value;
        },viewer.mouse));
        else child.stdin.write('advance\n');
        return (await lines.next()).value;
    };
    async function turn() {
        for(let step=1;step<=8;step++)changes.push(await turnFromIdle(step,rate,advance));
    }
    const tasks=await Promise.allSettled([turn(),measure('static-pages',host,viewer,fromClick?41:36,500,changes)]);
    for(const result of tasks)if(result.status==='rejected')throw result.reason;
    if(fromClick) {
        const first=tasks[1].value.timing.layouts.first_frame_ms;
        console.log('ACTIONS',JSON.stringify(clickTiming(starts,changes,first)));
    }
    console.log('PASS 8 switches from idle frame rate');
}

async function exercise(host,viewer) {
    if(!soak && !benchmark) await workbench(host,viewer);
    const initial=benchmark && await stats(viewer,'inbound-rtp');
    const child=spawn('/qa-seat',['-test.run','^TestSyntheticScene$',soak?'-test.timeout=90m':'-test.timeout=3m'],
        {env:{...process.env,DISPLAY:':94'},stdio:['pipe','pipe','inherit']});
    const ended=once(child,'close');
    const changes=[];
    const output=createInterface({input:child.stdout});
    output.on('line',line=>{
        if(/^layout [0-9]+$/.test(line)) changes.push(Number(line.slice(7)));
    });
    const lines=output[Symbol.asyncIterator]();
    const motion=async action=>{
        if(action!=='ready') child.stdin.write(action+'\n');
        assert.equal((await lines.next()).value,action);
    };
    const select=async profile=>{
        await button(viewer,'会话工具').click();
        const dialog=viewer.getByRole('dialog');
        await dialog.getByLabel('画质',{exact:true}).selectOption(profile);
        await button(dialog,'关闭').click();
    };
    let monitor;
    try {
        if(initial) monitor=await viewer.evaluateHandle(observePresentations);
        await motion('ready');
        await select(benchmark==='weak'?'auto':'balanced');
        if(fromIdle) {
            await motion('still');
            await staticPages(host,viewer,child,lines);
        } else if(benchmark==='weak') {
            const phases=weakPhases(!!process.env.FOLDREACH_RATE_CHANGE,repeatPages);
            for(const [index,[kind,seconds]] of phases.entries()) {
                await motion(kind);
                await measure('auto-'+kind+'-'+index,host,viewer,seconds,500,kind==='pages'?changes:null);
            }
        } else if(benchmark==='pages') {
            for(let i=1;i<=3;i++) {
                await motion('still');
                await delay(500);
                await motion('scroll');
                await measure('page-'+i,host,viewer,35,2500);
            }
            await motion('pages');
            await measure('layout-changes',host,viewer,18,500,changes);
        } else if(soak) await continuous(host,viewer,motion);
        else {
            const still=await measure('balanced-still',host,viewer);
            assert.ok(still.decode_fps<=6,'static capture did not slow down');
            await motion('scroll');
            const scroll=await measure('balanced-scroll',host,viewer);
            assert.ok(scroll.decode_fps>still.decode_fps,'capture did not recover');
            await motion('fast');
            await measure('balanced-fast',host,viewer);
            await motion('scroll');
            for(const profile of ['smooth','sharp']) {
                await select(profile);
                await measure(profile+'-scroll',host,viewer);
            }
        }
        if(initial) {
            const session=continuity(initial,await stats(viewer,'inbound-rtp'));
            assert.ok(session && session.decoded>0,'video statistics lost during the measurement');
            const times=await monitor.evaluate(recorder=>recorder.stop());
            assert.ok(times.length>=2,'no presentation timeline');
            console.log('CONTINUITY',JSON.stringify({...session,presented:times.length,...summarizeGaps(times)}));
        }
    } finally {
        child.stdin.end();
        if(monitor) {
            await monitor.evaluate(recorder=>{recorder.stop();}).catch(()=>{});
            await monitor.dispose().catch(()=>{});
        }
        const [status]=await ended;
        assert.equal(status,0);
    }
    if(soak) await standby(host,viewer);
    else if(!benchmark) {
        await select('balanced');
        await transfer(host,viewer);
    }
    await button(host,'停止并暂停无人值守').click();
    await host.getByText('无人值守已暂停',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    await measure('stopped',null,null,7);
}

module.exports={start,exercise,recordFrames,summarize,summarizeFrames,observePresentations,summarizeGaps,layoutTiming,continuity,weakPhases,turnFromIdle,clickForPage,clickTiming};
