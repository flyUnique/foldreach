import { validOpus } from '../core/audio';
import { CaptureRate, sendingAV1 } from './capture-rate';
import { EncoderCounters, EncoderPlan, MediaStats, encoderLoad, encoderPressure, scaleDown } from '../core/quality';
import { Fields, Input, Packet, Reason, Turn, bufferView, concat, ensure, fields, json, message, one, reason, utf8, validInput } from '../core/protocol';

export interface MediaEvents {
    opened(): void;
    ended(error?: Reason): void;
    path(relayed: boolean): void;
    video(track: MediaStreamTrack): void;
    input(input: Input): void;
    stats(value: MediaStats): void;
    extra(value:Fields): void;
    binary(value:Uint8Array):void;
    login(kind: string, value: Fields): void;
    segment(bytes: Uint8Array): void;
}

// Keep all negotiated profiles, retransmission and fallback codecs in their original order.
function preferDesktopVideo(video:RTCRtpTransceiver) {
    try {
        const codecs=RTCRtpSender.getCapabilities('video')?.codecs;
        if(!codecs || !video.setCodecPreferences) return;
        const preferred=(codec:RTCRtpCodec)=>codec.mimeType.toLowerCase()==='video/av1';
        const first=codecs.filter(preferred);
        if(first.length) video.setCodecPreferences([...first,...codecs.filter(codec=>!preferred(codec))]);
    } catch { /* A platform may advertise profiles it cannot select on a send-only transceiver. */ }
}

/** A single video sender or receiver and the negotiated Swift-compatible data channel. */
export class Media {
    private pc: RTCPeerConnection;
    private data: RTCDataChannel;
    private sender?: RTCRtpSender;
    private readonly crossNetwork:boolean;
    private pacing?: CaptureRate;
    private interval?: ReturnType<typeof setInterval>;
    private finishGathering?: () => void;
    private lastBeat = 0;
    private lastRate?: EncoderCounters & {bytes:number;packetsLost?:number;freezeCount?:number};
    private reportGeneration = 0;
    private shortRouteUntil = 0;
    private wakeBudgetUntil = 0;
    private previewTimer?:ReturnType<typeof setTimeout>;
    private extraPlayout = false;
    private playoutSamples = 0;
    private applying = false;
    private pending = false;
    private layersRejected = false;
    readonly plan = new EncoderPlan();
    private closed = false;

    constructor(private host: boolean, ice: Turn | undefined, private readonly events: MediaEvents,
        private readonly pacingMode:'capture'|'sender'='capture') {
        ensure(typeof RTCPeerConnection === 'function','unsupported');
        this.crossNetwork=!!ice;
        const servers: RTCIceServer[] = ice ? [
            {urls:'stun:' + ice.server + ':3478'},
            {urls:['turn:' + ice.server + ':3478?transport=udp','turn:' + ice.server + ':3478?transport=tcp'],
                username:ice.user,credential:ice.password}
        ] : [];
        this.pc = new RTCPeerConnection({iceServers:servers,iceTransportPolicy:ice?.relayOnly ? 'relay' : 'all'});
        this.pc.ondatachannel = event => event.channel.close();
        this.pc.oniceconnectionstatechange = () => {
            if (this.closed) return;
            if (['failed','disconnected'].includes(this.pc.iceConnectionState)) events.ended('network');
            else if (this.pc.iceConnectionState === 'closed') events.ended('closed');
        };
        this.pc.ontrack = event => {
            if (this.closed) return;
            if (host || event.track.kind !== 'video') { events.ended('invalid'); return; }
            event.track.onended = () => { if (!this.closed) events.ended('media'); };
            events.video(event.track);
        };
        this.data = this.pc.createDataChannel('foldreach/1',{negotiated:true,id:0,ordered:true});
        this.data.binaryType = 'arraybuffer';
        this.data.onopen = () => {
            if (this.closed) return;
            this.lastBeat = performance.now();
            this.interval = setInterval(() => this.pulse(),3000);
            events.opened();
            this.pulse();
        };
        this.data.onmessage = event => {
            if (this.closed) return;
            try { this.consume(event.data); }
            catch (error) { events.ended(reason(error,'invalid')); }
        };
        this.data.onclose = this.data.onerror = () => { if (!this.closed) events.ended('closed'); };
        if (host) {
            const video=this.pc.addTransceiver('video',{direction:'sendonly',streams:[new MediaStream()]});
            preferDesktopVideo(video);
            this.sender=video.sender;
        }
    }

    private pulse(): void {
        if (this.closed) return;
        try {
            ensure(performance.now()-this.lastBeat <= 12000,'network');
            this.send(message('heartbeat'));
            void this.report().catch(() => {});
        } catch (error) { this.events.ended(reason(error,'closed')); }
    }
    private async report(): Promise<void> {
        const track=this.sender?.track;
        const generation=++this.reportGeneration;
        const requested=performance.now();
        const stats = await this.pc.getStats();
        if (this.closed || generation!==this.reportGeneration || this.sender?.track!==track) return;
        const sample:MediaStats={};
        let interrupted=false;
        let nearby=false;
        stats.forEach(item => {
            if (item.type==='remote-inbound-rtp' && item.kind==='video') {
                if (Number.isFinite(item.fractionLost)) sample.loss=Math.max(0,item.fractionLost);
                if (Number.isFinite(item.roundTripTime)) sample.latency=Math.round(item.roundTripTime*1000);
            }
            if (item.type===(this.host?'outbound-rtp':'inbound-rtp') && item.kind==='video') {
                const bytes=this.host?item.bytesSent:item.bytesReceived;
                const {id,timestamp,framesEncoded,totalEncodeTime,mediaSourceId,packetsLost,freezeCount}=item;
                const previous=this.lastRate;
                if(previous && previous.id===id && bytes>=previous.bytes && timestamp>previous.timestamp) {
                    const elapsed=timestamp-previous.timestamp;
                    sample.bitrate=Math.round(8000*(bytes-previous.bytes)/elapsed);
                    interrupted=!this.host && elapsed<=6000 && item.jitter>=.005 &&
                        ((previous.packetsLost!=null && packetsLost>previous.packetsLost) ||
                         (previous.freezeCount!=null && freezeCount>previous.freezeCount));
                }
                const sourceFrames=this.host && mediaSourceId ? stats.get(mediaSourceId)?.frames : undefined;
                const counters={bytes,id,timestamp,framesEncoded,totalEncodeTime,mediaSourceId,sourceFrames,
                    packetsLost,freezeCount,frameWidth:item.frameWidth,frameHeight:item.frameHeight,qpSum:item.qpSum};
                if(this.host) {
                    sample.encodeLoad=encoderLoad(previous,item);
                    sample.cpuLimited=item.qualityLimitationReason==='cpu';
                    if(this.pacing?.senderLimit==null) Object.assign(sample,encoderPressure(previous,counters));
                }
                this.lastRate=Number.isFinite(bytes)?counters:undefined;
                sample.width=item.frameWidth;
                sample.height=item.frameHeight;
                sample.fps=item.framesPerSecond;
                sample.codec=stats.get(item.codecId)?.mimeType?.split('/')[1];
                sample.hardware=this.host?item.powerEfficientEncoder:item.powerEfficientDecoder;
            }
            if (item.type !== 'transport' || !item.selectedCandidatePairId) return;
            const pair = stats.get(item.selectedCandidatePairId);
            if (!pair) return;
            if (Number.isFinite(pair.availableOutgoingBitrate)) sample.available=pair.availableOutgoingBitrate;
            if (Number.isFinite(pair.currentRoundTripTime)) {
                sample.latency=Math.round(pair.currentRoundTripTime*1000);
                // The initial estimate alone is not a measurement. Require a
                // response on the selected pair, including on sub-ms links.
                nearby=Number.isSafeInteger(pair.responsesReceived) && pair.responsesReceived>0 &&
                    pair.currentRoundTripTime>=0 && pair.currentRoundTripTime<=.002;
            }
            const local = stats.get(pair.localCandidateId);
            const remote = stats.get(pair.remoteCandidateId);
            if (local && remote) this.events.path(local.candidateType === 'relay' || remote.candidateType === 'relay');
        });
        if (this.host) {
            if(!track) this.shortRouteUntil=nearby ? requested+1000 : 0;
            // A display track may initially report the requested size until capture starts.
            const previous=this.plan.current;
            if (track && this.plan.observe(sample) && previous!==this.plan.current) this.pacing?.wake();
            void this.tune();
            if(track && this.plan.limitingPreview) {
                clearTimeout(this.previewTimer);
                this.previewTimer=setTimeout(()=>{
                    if(this.closed || this.sender?.track!==track || track.readyState!=='live' || !this.plan.limitingPreview) return;
                    this.plan.finishPreviewBurst();
                    void this.tune();
                },250);
            }
        } else this.adjustPlayout(interrupted && (sample.latency??0)>=45);
        this.events.stats(sample);
    }
    /** Reuse the heartbeat. Local screen changes can spike jitter even on a clean link. */
    private adjustPlayout(uneven:boolean) {
        if(uneven===this.extraPlayout) {
            this.playoutSamples=0;
            return;
        }
        if(++this.playoutSamples<(uneven?2:3)) return;
        this.playoutSamples=0;
        try {
            const video=this.pc.getReceivers().find(r=>r.track.kind==='video');
            // Keep pre-existing preferences and fall back on runtimes without a writable target.
            if(!video || video.jitterBufferTarget!==(this.extraPlayout?60:null)) return;
            video.jitterBufferTarget=uneven?60:null;
            this.extraPlayout=uneven;
        } catch { /* The native receiver retains its own playout policy. */ }
    }
    /** Only change sender encodings, not desktop coordinates or the primary capture's authority. */
    private async tune(initialTrack?:MediaStreamTrack) {
        if (!this.sender || (!this.sender.track && !initialTrack) || this.closed) return;
        if (this.applying) { this.pending=true; return; }
        this.applying=true;
        try {
            do {
                this.pending=false;
                const sender=this.sender;
                const view=(sender.track??initialTrack)?.getSettings();
                const target=this.plan.target;
                const params=sender.getParameters();
                if (!params.encodings?.length || !view) return;
                const enc:RTCRtpEncodingParameters & {scalabilityMode?:string}=params.encodings[0];
                // AV1 can spread a large desktop change over temporal layers. Set the
                // mode only when it was negotiated, leaving existing modes untouched.
                const addLayers=!this.layersRejected && !enc.scalabilityMode && sendingAV1(params);
                const w=view.width??0,h=view.height??0;
                const scale=scaleDown(w,h,target);
                const rate=this.pacing?.senderLimit??target.rate;
                const bitrate=performance.now()<this.wakeBudgetUntil && sendingAV1(params) ? this.plan.wakeBitrate : target.bitrate;
                if(!addLayers && enc.maxBitrate===bitrate && enc.maxFramerate===rate && enc.scaleResolutionDownBy===scale) continue;
                enc.maxBitrate=bitrate;
                enc.maxFramerate=rate;
                enc.scaleResolutionDownBy=scale;
                if(addLayers) enc.scalabilityMode='L1T2';
                try { await sender.setParameters(params); }
                catch {
                    // Retry with fresh parameters. A newer quality or wake request wins.
                    if(addLayers) {
                        this.layersRejected=true;
                        this.pending=true;
                    }
                }
            } while (this.pending && !this.closed);
        } catch { /* Unsupported receivers retain WebRTC's built-in rate control. */ }
        finally { this.applying=false; }
    }
    select(profile:unknown) { this.plan.select(profile);this.pacing?.wake();void this.tune(); }
    private consume(buffer: unknown): void {
        ensure(buffer instanceof ArrayBuffer && buffer.byteLength > 0 && buffer.byteLength <= 16385);
        const data = new Uint8Array(buffer);
        if (data[0] === 0) {
            ensure(data.length > 1 && !this.host);
            this.events.segment(data.subarray(1));
            return;
        }
        if (data[0]===1 || data[0]===2 || data[0]===3) { this.events.binary(data); return; }
        ensure(data.length <= 1024);
        const [kind,value] = one(json(data));
        switch (kind) {
        case 'extra':this.events.extra(fields(value._0));break;
        case 'heartbeat': this.lastBeat = performance.now(); break;
        case 'end': this.events.ended(); break;
        case 'input':
            ensure(this.host && validInput(value._0));
            this.events.input(value._0);
            break;
        case 'login':
            ensure(!this.host);
            this.events.login(...one(value._0));
            break;
        default: this.events.ended('invalid');
        }
    }
    send(packet: Packet): void {
        const payload = utf8(JSON.stringify(packet));
        ensure(payload.length <= 1024 && this.data.readyState === 'open' &&
            this.data.bufferedAmount < ('input' in packet ? 262144 : 524288),'closed');
        this.data.send(payload);
    }
    binary(data:Uint8Array):void {
        ensure(!this.closed && this.data.readyState==='open' &&
            (data[0]===1 && data.length>21 && data.length<=12309 || data[0]===2 && data.length===641 ||
                data[0]===3 && validOpus(data.subarray(1))));
        if (data[0]!==1 && this.data.bufferedAmount>24576) return;
        ensure(this.data.bufferedAmount<262144,'closed');
        this.data.send(bufferView(data));
    }
    segment(data: Uint8Array): void {
        ensure(data.length > 0 && data.length <= 16384 && this.data.readyState === 'open' &&
            this.data.bufferedAmount < 393216,'closed');
        this.data.send(concat(Uint8Array.of(0),data));
    }

    async offer(): Promise<string> { return this.gather(await this.pc.createOffer()); }
    async finish(sdp: unknown): Promise<void> {
        ensure(typeof sdp === 'string');
        await this.pc.setRemoteDescription({type:'answer',sdp});
        ensure(this.pc.getTransceivers().length === 1 && this.pc.getTransceivers()[0].currentDirection === 'sendonly','media');
    }
    async answer(sdp: unknown): Promise<string> {
        ensure(typeof sdp === 'string');
        await this.pc.setRemoteDescription({type:'offer',sdp});
        ensure(this.pc.getReceivers().length === 1 && this.pc.getReceivers()[0].track.kind === 'video','media');
        return this.gather(await this.pc.createAnswer());
    }
    private async gather(description: RTCSessionDescriptionInit): Promise<string> {
        await this.pc.setLocalDescription(description);
        const pc=this.pc;
        if (!this.closed && pc.iceGatheringState!=='complete') {
            await new Promise<void>(resolve=>{
                let grace:ReturnType<typeof setTimeout>|undefined;
                const finish=()=>{
                    if(this.finishGathering!==finish) return;
                    clearTimeout(deadline);
                    clearTimeout(grace);
                    pc.onicecandidate=pc.onicegatheringstatechange=null;
                    this.finishGathering=undefined;
                    resolve();
                };
                const deadline=setTimeout(finish,8000);
                const relay=()=>{
                    if(this.finishGathering===finish) grace??=setTimeout(finish,400);
                };
                this.finishGathering=finish;
                pc.onicegatheringstatechange=()=>{ if(pc.iceGatheringState==='complete') finish(); };
                pc.onicecandidate=({candidate})=>{
                    if(!candidate) finish();
                    else if(candidate.type==='relay' || candidate.candidate?.includes(' typ relay')) relay();
                };
                // A fast relay may already be in the description when setLocalDescription resolves.
                if(pc.localDescription?.sdp.includes(' typ relay')) relay();
            });
        }
        const sdp = this.pc.localDescription?.sdp;
        ensure(!this.closed && sdp && sdp.includes('a=candidate:'),'media');
        return sdp;
    }
    async publish(track: MediaStreamTrack): Promise<void> {
        ensure(this.sender && !this.closed && track.kind === 'video' && track.readyState === 'live','media');
        track.contentHint = 'detail';
        this.pacing?.close();
        this.pacing=undefined;
        this.wakeBudgetUntil=0;
        const sender=this.sender;
        // The data channel opens before video. Reuse that heartbeat when it
        // confirms a nearby route, avoiding a second large AV1 keyframe.
        let preview=this.crossNetwork && !sender.track;
        clearTimeout(this.previewTimer);
        let av1=false;
        if(preview) {
            try {
                av1=sendingAV1(sender.getParameters());
                if(av1 && performance.now()<this.shortRouteUntil) preview=false;
            }
            catch { /* Keep the smaller first frame while the codec is unknown. */ }
        }
        this.plan.start(preview,av1);
        // Starting at full capture size can queue another keyframe immediately after the resize.
        if(!sender.track) {
            await this.tune(track);
            ensure(!this.closed && sender===this.sender && track.readyState==='live','media');
        }
        await sender.replaceTrack(track);
        this.lastRate=undefined;
        await this.tune();
        if(preview && av1 && this.plan.selected==='auto' && !this.closed && sender.track===track) {
            this.previewTimer=setTimeout(()=>{
                if(!this.closed && sender.track===track && track.readyState==='live' &&
                   this.plan.selected==='auto' && !this.lastRate) void this.report().catch(()=>{});
            },1000);
        }
        if(!this.closed && sender.track===track && typeof sender.getStats==='function' &&
           typeof track.applyConstraints==='function' && typeof track.getConstraints==='function')
            this.pacing=new CaptureRate(sender,track,this.pacingMode==='sender'?()=>void this.tune():undefined);
    }
    wakeCapture() { this.pacing?.wake(); }
    screenIdle(idle:boolean) {
        this.pacing?.hint(idle);
        if(!idle || !this.pacing || this.pacingMode!=='capture') return;
        // The X11 observer renews idle every two seconds. Carry the lower
        // limit over a change, then let the normal heartbeat release it.
        const now=performance.now(),first=now>=this.wakeBudgetUntil;
        this.wakeBudgetUntil=now+3000;
        if(first) void this.tune();
    }
    close(): void {
        if (this.closed) return;
        this.closed = true;
        this.finishGathering?.();
        clearInterval(this.interval);
        clearTimeout(this.previewTimer);
        this.pacing?.close();
        this.pacing=undefined;
        try { if (this.data.readyState === 'open') this.send(message('end')); } catch { /* peer left */ }
        this.data.onmessage=this.data.onopen=this.data.onclose=this.data.onerror=null;
        this.pc.ontrack=this.pc.ondatachannel=this.pc.oniceconnectionstatechange=null;
        this.data.close();
        // Desktop owns the capture. The receiver and its handlers belong to this peer.
        if(this.sender) {
            try { this.pc.removeTrack(this.sender); } catch { /* already closed */ }
            this.sender=undefined;
        }
        for(const {track} of this.pc.getReceivers()) {
            track.onended=null;
            track.stop();
        }
        for(const transceiver of this.pc.getTransceivers()) {
            try { transceiver.stop(); } catch { /* Not supported by older WebViews. */ }
        }
        this.pc.close();
    }
}
