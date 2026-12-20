type VideoCounters=Pick<RTCOutboundRtpStreamStats,
    'timestamp'|'framesEncoded'|'framesSent'|'frameWidth'|'frameHeight'|'bytesSent'|'qualityLimitationReason'>;

/** Read the first negotiated codec without changing the sender's preferences. */
export function sendingAV1(parameters:RTCRtpSendParameters) {
    return parameters.codecs?.[0]?.mimeType.toLowerCase()==='video/av1';
}

/** Infer repeated frames from the existing encoder. No second stream or desktop pixel readback. */
export class ScreenActivity {
    private previous?:VideoCounters;
    private quietSince?:number;
    private average?:number;
    private reduced=false;
    private lastSteady=0;

    wake() {
        this.previous=undefined;
        this.quietSince=this.average=undefined;
        this.reduced=false;
    }

    observe(sample?:VideoCounters):boolean {
        if(!sample || !sample.frameWidth || !sample.frameHeight || sample.framesEncoded==null ||
           sample.bytesSent==null || (sample.qualityLimitationReason && sample.qualityLimitationReason!=='none')) {
            this.wake();
            return false;
        }
        const old=this.previous;
        if(!old || old.frameWidth!==sample.frameWidth || old.frameHeight!==sample.frameHeight ||
           sample.timestamp-old.timestamp>1200 || sample.timestamp<old.timestamp ||
           sample.framesEncoded<old.framesEncoded! || sample.bytesSent<old.bytesSent!) {
            this.wake();
            this.previous=sample;
            return false;
        }
        const count=sample.framesEncoded-old.framesEncoded!;
        if(!count) {
            // Transport probes can increase RTP bytes without a new video frame.
            // Preserve the time of the last real frame for the stall check above.
            if(this.reduced && sample.bytesSent!==old.bytesSent &&
               sample.framesSent===sample.framesEncoded && sample.framesSent===old.framesSent) {
                this.previous={...old,bytesSent:sample.bytesSent};
            }
            return this.reduced;
        }
        // An encoder can report a frame one poll before its bytes. Wake on
        // the frame, using both counters from the same point next time.
        if(this.reduced && count===1 && sample.bytesSent===old.bytesSent) {
            this.reduced=false;
            return false;
        }
        this.previous=sample;
        const bytes=(sample.bytesSent-old.bytesSent!)/count;
        const low=bytes>0 && bytes<100+sample.frameWidth*sample.frameHeight/3650;
        const steady=low && (this.average==null || Math.abs(bytes-this.average)<=Math.max(20,this.average*.06));
        if(!steady) {
            // Wake immediately but remember the baseline through short refresh bursts.
            const brief=count<=4 && sample.framesSent===sample.framesEncoded && sample.timestamp-old.timestamp<150;
            if((count>=3 && !brief) || sample.timestamp-this.lastSteady>600 || this.quietSince===undefined ||
               this.lastSteady-this.quietSince<1600) {
                this.quietSince=undefined;
                this.average=undefined;
            }
            this.reduced=false;
            return false;
        }
        this.lastSteady=sample.timestamp;
        this.average=this.average==null ? bytes : (this.average*3+bytes)/4;
        this.quietSince??=sample.timestamp;
        this.reduced=sample.timestamp-this.quietSince>=1600;
        return this.reduced;
    }
}

const idleRate=5;

/** Owns one polling loop for an already authorized track. Desktop stops the track on release. */
export class CaptureRate {
    private readonly activity=new ScreenActivity();
    private readonly original:MediaTrackConstraints;
    private timer?:ReturnType<typeof setTimeout>;
    private detailTimer?:ReturnType<typeof setTimeout>;
    private closed=false;
    private requested=false;
    private applied=false;
    private applying=false;
    private epoch=0;

    constructor(private sender:RTCRtpSender,private track:MediaStreamTrack,private readonly retuneSender?:()=>void) {
        this.original=track.getConstraints();
        this.schedule();
    }
    /** Windows limits encoding without restarting the desktop capturer. Media serializes sender changes. */
    get senderLimit() { return this.retuneSender && this.requested ? idleRate : undefined; }
    private get active() {
        return !this.closed && this.track.readyState==='live' && this.sender.track===this.track;
    }
    private schedule(afterIdle=false) {
        if(this.active) this.timer=setTimeout(()=>void this.sample(),this.requested || afterIdle ? 100 : 250);
    }
    /** A live single-display observer is authoritative. Expiry restores the portable fallback. */
    hint(idle:boolean) {
        if(!this.active) return;
        this.epoch++;
        clearTimeout(this.timer);
        this.activity.wake();
        this.requested=idle;
        void this.apply();
        this.timer=setTimeout(()=>{
            this.wake();
            this.schedule();
        },3500);
    }
    private async sample() {
        if(!this.active) return;
        const generation=this.epoch;
        let video:VideoCounters|undefined;
        try {
            const stats=await this.sender.getStats();
            stats.forEach(item=>{
                if(item.type==='outbound-rtp' && item.kind==='video') video=item;
            });
        } catch {
            if(this.active && generation===this.epoch) {
                this.wake();
                this.timer=setTimeout(()=>void this.sample(),2000);
            }
            return;
        }
        if(!this.active || generation!==this.epoch) return;
        // A Windows sender can see a transport burst in the same sample as a
        // real frame. Resume immediately and check once at the idle interval.
        const afterIdle=!!this.retuneSender && this.requested;
        this.requested=this.activity.observe(video);
        void this.apply();
        this.schedule(afterIdle);
    }
    wake() {
        this.activity.wake();
        this.requested=false;
        void this.apply();
    }
    private get needsMotionHint() {
        try {
            const parameters=this.sender.getParameters();
            return (parameters.encodings[0]?.scaleResolutionDownBy??1)>1 && !sendingAV1(parameters);
        }
        catch { return false; }
    }
    private restoreDetail() {
        if(this.detailTimer===undefined) return;
        clearTimeout(this.detailTimer);
        this.detailTimer=undefined;
        if(this.active && this.track.contentHint==='motion') this.track.contentHint='detail';
    }
    private async apply() {
        if(this.applying || this.applied===this.requested || !this.active) return;
        if(this.retuneSender) {
            this.applied=this.requested;
            this.retuneSender();
            return;
        }
        this.applying=true;
        try {
            while(this.active && this.applied!==this.requested) {
                const idle=this.requested;
                // Scaled fallback codecs can burst on wake. AV1 is faster on
                // large layout changes when it keeps the same content hint.
                if(idle) this.restoreDetail();
                else if(this.track.contentHint==='detail' && this.needsMotionHint) {
                    this.track.contentHint='motion';
                    this.detailTimer=setTimeout(()=>this.restoreDetail(),450);
                }
                await this.track.applyConstraints(idle ?
                    {...this.original,frameRate:{ideal:idleRate,max:idleRate}} : this.original);
                this.applied=idle;
            }
        } catch {
            // Unsupported constraints must not prevent an otherwise valid desktop.
            if(this.active && this.applied) {
                const fallback={...this.original};
                delete fallback.frameRate;
                await this.track.applyConstraints(fallback).catch(()=>{});
            }
            this.close();
        } finally { this.applying=false; }
    }
    close() {
        this.restoreDetail();
        this.closed=true;
        clearTimeout(this.timer);
        this.activity.wake();
    }
}
