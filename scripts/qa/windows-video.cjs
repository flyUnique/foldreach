'use strict';

// Only run inside the disposable, checksum-verified test workbench. This
// fixture never requests a desktop, real device, remote endpoint or input.
async function syntheticVideo() {
    const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
    async function gather(pc,description) {
        await pc.setLocalDescription(description);
        for(let n=0;n<100 && pc.iceGatheringState!=='complete';n++) await delay(50);
        if(pc.iceGatheringState!=='complete' || !pc.localDescription?.sdp.includes('a=candidate:')) return;
        return pc.localDescription;
    }
    const counts={sent:[],decoded:[],codecs:[]};
    for(const [width,preferred] of [[1280,null],[1920,'h264'],[1920,'av1']]) {
        const canvas=document.createElement('canvas');
        canvas.width=width;
        canvas.height=width*9/16;
        const ctx=canvas.getContext('2d');
        const video=document.createElement('video');
        video.muted=true;
        video.width=256;
        const a=new RTCPeerConnection({iceServers:[]});
        const b=new RTCPeerConnection({iceServers:[]});
        let stream,channel;
        try {
            document.body.append(video);
            stream=canvas.captureStream(30);
            const track=stream.getVideoTracks()[0];
            track.contentHint='detail';
            const videoLine=a.addTransceiver(track,{direction:'sendonly'});
            const tx=videoLine.sender;
            // Keep the old default/H264 coverage and exercise the new desktop choice.
            if(preferred) {
                const capabilities=RTCRtpSender.getCapabilities('video')?.codecs??[];
                const matches=c=>c.mimeType.toLowerCase()==='video/'+preferred;
                if(capabilities.some(matches)) videoLine.setCodecPreferences([
                    ...capabilities.filter(matches),...capabilities.filter(c=>!matches(c))
                ]);
            }
            let displayed=false;
            video.onresize=()=>{
                if(video.videoWidth===width && video.videoHeight===canvas.height) displayed=true;
            };
            channel=a.createDataChannel('qa',{negotiated:true,id:0});
            b.createDataChannel('qa',{negotiated:true,id:0});
            b.ontrack=e=>{
                video.srcObject=new MediaStream([e.track]);
                void video.play().catch(()=>{});
            };
            const offer=await gather(a,await a.createOffer());
            if(!offer) return {failed:'ice'};
            await b.setRemoteDescription(offer);
            const answer=await gather(b,await b.createAnswer());
            if(!answer) return {failed:'ice'};
            await a.setRemoteDescription(answer);
            for(let n=0;n<100 && channel.readyState!=='open';n++) await delay(50);
            if(channel.readyState!=='open') return {failed:'transport'};
            for(let n=0;n<84;n++) {
                if(n%28===0) {
                    const params=tx.getParameters();
                    Object.assign(params.encodings[0],{maxFramerate:n===28?18:30,
                        scaleResolutionDownBy:n===28?1.5:1,maxBitrate:n===28?1500000:4000000});
                    if(preferred==='av1' && params.codecs?.[0]?.mimeType.toLowerCase()==='video/av1')
                        params.encodings[0].scalabilityMode='L1T2';
                    await tx.setParameters(params);
                }
                ctx.fillStyle=n%20<10?'#24395b':'#eceff4';
                ctx.fillRect(0,0,width,canvas.height);
                ctx.fillStyle=n%20<10?'#eceff4':'#24395b';
                for(let j=0;j<30;j++) ctx.fillRect((n*11+j*49)%width,j*34,width/5,12);
                await delay(35);
            }
            const out=[...(await a.getStats()).values()].find(r=>r.type==='outbound-rtp' && r.kind==='video');
            const stats=await b.getStats();
            const input=[...stats.values()].find(r=>r.type==='inbound-rtp' && r.kind==='video');
            if(channel.readyState!=='open') return {failed:'transport'};
            if(!displayed || !video.videoWidth) return {failed:'render'};
            counts.codecs.push(stats.get(input?.codecId)?.mimeType?.split('/')[1].toUpperCase());
            counts.sent.push(out.framesEncoded);
            counts.decoded.push(input.framesDecoded);
        } finally {
            channel?.close();
            stream?.getTracks().forEach(track=>track.stop());
            a.close();
            b.close();
            video.onresize=null;
            video.srcObject=null;
            video.remove();
        }
    }
    return counts;
}

function selectWorkbench(targets,port) {
    const pages=targets.filter(t=>t.type==='page' && t.url==='foldreach://app/index.html');
    if(pages.length!==1) return;
    const url=pages[0].webSocketDebuggerUrl;
    if(new RegExp('^ws://127[.]0[.]0[.]1:'+port+'/devtools/page/[A-Fa-f0-9]{32}$').test(url)) return url;
}

// The caller owns the fixed localhost port check. Do not print exceptions,
// DevTools messages, WebRTC descriptions, or the temporary profile path.
function runFixture(socket,timeout) {
    return new Promise((resolve,reject)=>{
        let done=false;
        function finish(reason,counts) {
            if(done) return;
            done=true;
            clearTimeout(timer);
            if(reason) reject(Error(reason));
            else resolve(counts);
            socket.close();
        }
        const timer=setTimeout(()=>finish('timeout'),timeout);
        socket.addEventListener('close',()=>finish('closed'));
        socket.addEventListener('error',()=>finish('socket'));
        socket.addEventListener('open',()=>{
            try {
                socket.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{
                    expression:`(${syntheticVideo.toString()})()`,awaitPromise:true,returnByValue:true
                }}));
            } catch { finish('socket'); }
        });
        socket.addEventListener('message',event=>{
            try {
                const packet=JSON.parse(event.data);
                if(packet.method==='Inspector.targetCrashed') return finish('renderer');
                if(packet.id!==1) return;
                if(packet.error || packet.result?.exceptionDetails) return finish('exception');
                const {sent,decoded,codecs,failed}=packet.result?.result?.value??{};
                if(['ice','transport','render'].includes(failed)) return finish(failed);
                const valid=a=>Array.isArray(a) && a.length===3 && a.every(n=>Number.isSafeInteger(n) && n>=12);
                if(!valid(sent) || !valid(decoded) || !Array.isArray(codecs) || codecs.length!==3 ||
                   codecs.some(c=>!['VP8','VP9','AV1','H264','H265'].includes(c))) return finish('incomplete');
                finish(null,{sent,decoded,codecs});
            } catch { finish('invalid'); }
        });
    });
}

async function main() {
    const port=Number(process.argv[2]);
    if(process.env.ELECTRON_RUN_AS_NODE!=='1' || process.env.FOLDREACH_TEST_SURFACE!=='1' ||
        !Number.isInteger(port) || port<1024 || port>65535) throw Error('fixture');
    const response=await fetch(`http://127.0.0.1:${port}/json/list`,{redirect:'error',signal:AbortSignal.timeout(5000)});
    const url=selectWorkbench(await response.json(),port);
    if(!url) throw Error('target');
    const counts=await runFixture(new WebSocket(url),30000);
    console.log(JSON.stringify(counts));
}

module.exports={selectWorkbench,runFixture};
if(require.main===module) main().catch(e=>{
    const allowed=['closed','renderer','exception','incomplete','invalid','timeout','socket','target','fixture','ice','transport','render'];
    console.error('Synthetic video failed',allowed.includes(e.message)?e.message:'setup');
    process.exitCode=1;
});
