'use strict';

// Only loaded by the disposable Wine/Xvfb pair. Draw the same page IDs on either host.
const fs=require('node:fs');
const assert=require('node:assert/strict');
const {setTimeout:delay}=require('node:timers/promises');
const {recordFrames,summarizeFrames,layoutTiming}=require('./resources.cjs');

function summarizePages(changes,{origin,frames}) {
    assert.equal(changes.length,8,'incomplete synthetic page sequence');
    const layouts=layoutTiming(changes,frames,origin,true);
    assert.ok(layouts.missing<layouts.count,'no synthetic markers received');
    return layouts;
}

// Use the shortest round trip to bound the clock difference. Reject excessive
// uncertainty rather than guessing a time offset between Wine and Linux.
function clockCheck(samples) {
    const best=samples.slice().sort((a,b)=>(a.end-a.start)-(b.end-b.start))[0];
    assert.ok(best && best.end>=best.start && best.end-best.start<=20);
    assert.ok(best.value>=best.start-2 && best.value<=best.end+2);
    return best.end-best.start;
}

function videoRate(before,after) {
    assert.ok(before.id && before.id===after.id && after.time>before.time && after.frames>before.frames);
    return Math.round(100000*(after.frames-before.frames)/(after.time-before.time))/100;
}

async function checkTime(viewer) {
    const samples=[];
    for(let i=0;i<8;i++) {
        const start=Date.now();
        const value=await viewer.evaluate(()=>performance.timeOrigin+performance.now());
        samples.push({start,value,end:Date.now()});
    }
    return clockCheck(samples);
}

async function readVideo(viewer,relay) {
    const stats=await viewer.evaluate(async()=>{
        const report=await window.qaPeer.getStats();
        const video=[...report.values()].find(v=>v.kind==='video' && v.type==='inbound-rtp');
        const pair=report.get(report.get(video.transportId)?.selectedCandidatePairId);
        return {id:video.id,time:video.timestamp,frames:video.framesDecoded,width:video.frameWidth,
            codec:report.get(video.codecId)?.mimeType.split('/')[1],
            local:report.get(pair?.localCandidateId)?.candidateType,
            remote:report.get(pair?.remoteCandidateId)?.candidateType};
    });
    assert.ok(stats.local && stats.remote && stats.width>0 && /^[A-Z0-9]+$/.test(stats.codec));
    assert.equal(stats.local==='relay'||stats.remote==='relay',relay);
    return stats;
}

async function measure(viewer,system,relay,waitUntil) {
    assert.ok(fs.existsSync('/.dockerenv') && process.getuid()!==0 && process.env.FOLDREACH_VIDEO_TEST==='pages');
    const send=name=>fs.writeFileSync('/signals/'+name,'',{flag:'wx'});
    const progress=()=>fs.readFileSync('/signals/scene','utf8').split('\n');
    send('start-scene');
    try {
        for(const scene of ['fast','pages']) {
            if(scene==='pages') send('start-pages');
            await waitUntil(()=>progress().includes(scene),6000);
            await delay(scene==='pages'?150:1500);
            const start=await checkTime(viewer);
            const before=await readVideo(viewer,relay);
            const sample=await viewer.evaluate(recordFrames,{duration:scene==='pages'?18000:20000,marked:scene==='pages'});
            const after=await readVideo(viewer,relay);
            const clock_ms=Math.max(start,await checkTime(viewer));
            assert.ok(sample.frames.length>0);
            const timing=summarizeFrames(sample.frames);
            if(scene==='pages') {
                const changes=progress().filter(x=>/^layout \d+$/.test(x)).map(x=>Number(x.slice(7)));
                timing.layouts=summarizePages(changes,sample);
            }
            const result={host:system,scene,relay,codec:after.codec,width:after.width,clock_ms,
                decoded:after.frames-before.frames,decode_fps:videoRate(before,after),timing};
            console.log('PAIR',JSON.stringify(result));
        }
    } finally {
        send('end-scene');
    }
    await waitUntil(()=>fs.existsSync('/signals/scene-closed'),6000);
}

module.exports={clockCheck,videoRate,summarizePages,measure};
