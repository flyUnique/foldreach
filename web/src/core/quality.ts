import { ensure } from './protocol';

export const plans = {
    smooth:   {width:1280,height:720,rate:18,bitrate:1500000},
    balanced: {width:1920,height:1080,rate:30,bitrate:4000000},
    sharp:    {width:2560,height:1440,rate:30,bitrate:8000000}
};

export function scaleDown(width:number,height:number,target:{width:number;height:number}) {
    return Math.max(1,Math.max(width,height)/target.width,Math.min(width,height)/target.height);
}

/** A capture hint in physical pixels. Input coordinates continue to use the logical display size. */
export function captureSize(width:number,height:number,scaleFactor?:number) {
    const limit=plans.sharp;
    if(!scaleFactor || scaleFactor<0 || !Number.isFinite(scaleFactor))
        return {width:limit.width,height:limit.height};
    const ratio=scaleFactor/scaleDown(width*scaleFactor,height*scaleFactor,limit);
    return {width:Math.max(1,Math.round(width*ratio)),height:Math.max(1,Math.round(height*ratio))};
}
type Level = keyof typeof plans;
export type Quality = 'auto'|Level;
export type Sample = {loss?:number;latency?:number;available?:number;encodeLoad?:number;cpuLimited?:boolean};
export type EncoderCounters = {
    id:string;timestamp:number;framesEncoded?:number;totalEncodeTime?:number;
    mediaSourceId?:string;sourceFrames?:number;frameWidth?:number;frameHeight?:number;qpSum?:number
};

/** VP8 can skip most of a moving desktop without reporting CPU or bandwidth pressure.
 * Compare one active source and one encoder over the same heartbeat interval. */
export function encoderPressure(previous:EncoderCounters|undefined,next:EncoderCounters) {
    if(!previous || previous.id!==next.id || !next.mediaSourceId || previous.mediaSourceId!==next.mediaSourceId ||
       previous.framesEncoded==null || next.framesEncoded==null ||
       previous.sourceFrames==null || next.sourceFrames==null) return;
    const seconds=(next.timestamp-previous.timestamp)/1000;
    const captured=next.sourceFrames-previous.sourceFrames;
    const encoded=next.framesEncoded-previous.framesEncoded;
    if(!(seconds>=1 && seconds<=6 && Number.isFinite(captured) && captured>=18*seconds && encoded>0)) return;
    // The first high-resolution frames after a resize can use unusually coarse quantization.
    const settled=next.frameWidth && next.frameHeight &&
        previous.frameWidth===next.frameWidth && previous.frameHeight===next.frameHeight;
    const qp=settled && next.qpSum!=null && previous.qpSum!=null ? (next.qpSum-previous.qpSum)/encoded : 0;
    return {missingFrames:encoded<18*seconds && encoded<captured*.6,highQuantization:qp>=92 && qp<=127};
}

/** Fraction of this interval spent encoding, independent of the number of cores.
 * Sparse updates and intentionally slow still frames are cheap. Ignore discontinuities. */
export function encoderLoad(previous:EncoderCounters|undefined,next:EncoderCounters):number|undefined {
    if(!previous || previous.id!==next.id || previous.framesEncoded==null || next.framesEncoded==null ||
       previous.totalEncodeTime==null || next.totalEncodeTime==null) return;
    const elapsed=next.timestamp-previous.timestamp;
    const frames=next.framesEncoded-previous.framesEncoded;
    const seconds=next.totalEncodeTime-previous.totalEncodeTime;
    if(!(elapsed>=1000 && elapsed<=6000 && frames>0 && seconds>=0) || !Number.isFinite(seconds)) return;
    return Math.min(1,seconds*1000/elapsed);
}
export interface MediaStats extends Sample {
    missingFrames?:boolean;
    highQuantization?:boolean;
    bitrate?:number;
    fps?:number;
    width?:number;
    height?:number;
    codec?:string;
    hardware?:boolean;
}

function balancedTargets(bitrate:number) {
    return {
        detail:{...plans.balanced,bitrate},
        motion:{...plans.smooth,rate:plans.balanced.rate,bitrate}
    };
}
const quietRate=240_000;
const collapseRate=1_100_000;
const compactRecovery=1_820_000;
const previewHeadroom=1_620_000;
const detailRecovery=4_650_000;
const full=balancedTargets(plans.balanced.bitrate);
const medium=balancedTargets(3_000_000);
const limited=balancedTargets(2_100_000);
const preview={...plans.smooth,rate:30,bitrate:1_400_000};
const narrow={detail:preview,motion:preview};
const restoring={...preview,bitrate:360_000};
const compactVideo={width:768,height:432,rate:30,bitrate:950_000};
const compact={detail:compactVideo,motion:compactVideo};
const compactSmooth={...compactVideo,rate:plans.smooth.rate};
const probe={detail:limited.motion,motion:limited.motion};
const widePreview={...preview,bitrate:2_800_000};
const wide={detail:widePreview,motion:widePreview};

/** Penalize repeated bad samples quickly. Increase demand one step at a time, only with evidence of spare capacity. */
export class EncoderPlan {
    selected: Quality = 'auto';
    current: Level = 'balanced';
    private bad = 0;
    private good = 0;
    private budget = full;
    private headroom = 0;
    private lastEstimate?:number;
    private shortfall = 0;
    private congested = 0;
    private reached720p = false;
    private startingAV1 = false;
    private restoring720p = false;
    private get previewing() {
        return this.budget===compact || this.budget===narrow || this.budget===probe || this.budget===wide;
    }
    private reduced = false;
    private motionSamples = 0;
    get target() {
        if(this.current==='smooth' && this.budget===compact) return compactSmooth;
        if(this.current!=='balanced') return plans[this.current];
        if(this.restoring720p) return restoring;
        return this.reduced ? this.budget.motion : this.budget.detail;
    }
    get limitingPreview() { return this.restoring720p; }
    finishPreviewBurst() { this.restoring720p=false; }
    /** Reserve headroom for the first large frame on a narrow AV1 uplink. */
    get wakeBitrate() {
        return this.selected==='auto' && this.budget===narrow ? Math.min(1_000_000,this.target.bitrate) : this.target.bitrate;
    }
    /** Bound the first keyframe until a cross-network sender has a usable route estimate. */
    start(remote:boolean,av1=false) {
        const previous=this.budget;
        this.resetMotion();
        if(remote) this.reached720p=false;
        if(this.selected==='auto') {
            this.startingAV1=remote && av1;
            this.budget=this.startingAV1 ? compact : remote ? narrow : previous;
        }
    }
    resetMotion() {
        this.budget=full;
        this.startingAV1=false;
        this.restoring720p=false;
        this.lastEstimate=undefined;
        this.headroom=this.shortfall=this.congested=0;
        this.reduced=false;
        this.motionSamples=0;
    }
    select(value:unknown):void {
        ensure(value==='auto' || value==='smooth' || value==='balanced' || value==='sharp');
        this.selected=value;
        this.current=value==='auto' ? 'balanced' : value;
        this.good=this.bad=0;
        this.resetMotion();
    }
    /** Separate a sustained collapse at full size from a single low reading
     * on a quiet preview. Changing the resolution costs another keyframe. */
    private needsCompact({bitrate,fps,loss}:MediaStats, available:number, latency:number) {
        // A full-size stream can otherwise spend two keyframes on the same
        // bandwidth drop. Require a second low reading or a visible stall
        // while still sending more data than the link can carry.
        if(this.budget===full && this.current==='balanced' && available<collapseRate) {
            const confirmed=this.lastEstimate!=null && this.lastEstimate<collapseRate;
            const stalled=latency>=150 && fps!=null && fps>0 && fps<12 &&
                bitrate!=null && bitrate>available && bitrate>=quietRate;
            if(confirmed || stalled) return true;
        }
        if(fps==null || fps<=0 || (bitrate!=null && bitrate<quietRate)) {
            this.congested=0;
            return false;
        }
        const struggling=fps<22 || (loss??0)>=.02 || latency>=150;
        if(available>=compactRecovery && !struggling) this.reached720p=true;
        this.congested=available<(struggling ? previewHeadroom : 1_500_000) ? this.congested+1 : 0;
        if(fps<20 && available<750_000 && (bitrate!=null || fps>5)) return true;
        return bitrate!=null && this.congested>=(struggling ? 2 : 3) && (struggling || !this.reached720p);
    }
    /** A capped sender can plateau near twice its limit. Probe at the same
     * resolution before requesting a larger keyframe. */
    private updateRemote(sample:MediaStats,available:number,latency:number) {
        const {codec,loss,cpuLimited,encodeLoad,bitrate}=sample;
        const layered=codec==='AV1';
        // A small first frame prevents a startup queue. A healthy video
        // estimate can restore 720p as soon as video is flowing. After an
        // actual downgrade require the usual two strong readings.
        const rise=this.startingAV1 ? previewHeadroom : this.budget===compact ? compactRecovery :
            this.budget===narrow ? 2_680_000 :
            layered && this.budget===wide ? detailRecovery : 3_500_000;
        const spare=available>=rise && !cpuLimited && (encodeLoad??0)<.30 && (loss??0)<.02 &&
            latency<(this.startingAV1 ? 280 : 150);
        const quiet=bitrate!=null && bitrate>=0 && bitrate<quietRate;
        const confirming=layered && this.budget===wide;
        // A sparse stream can retain an estimate from before an uplink
        // drop. Count only distinct estimates while the picture is quiet.
        if(!spare || (confirming && !quiet)) this.headroom=0;
        else if(!confirming || this.lastEstimate!==available) this.headroom=Math.min(2,this.headroom+1);
        if(layered && (this.needsCompact(sample,available,latency) || this.budget===compact)) {
            // A distant route with headroom still needs two readings.
            const ready=this.startingAV1 && spare && latency<150 && (sample.fps??0)>0;
            // The first larger frame is a keyframe. Bound that burst
            // briefly without waiting for the next heartbeat.
            this.restoring720p=this.budget===compact && (ready || this.headroom>=2) && available<2_800_000;
            this.budget=ready || this.headroom>=2 ? narrow : compact;
            if(this.budget===narrow) this.headroom=0;
            return;
        }
        this.shortfall=available<4_050_000 ? this.shortfall+1 : 0;
        if(layered && this.budget===full && this.shortfall<2) return;
        if(available<2_450_000) this.budget=narrow;
        else if(this.headroom>=2) {
            const stale=this.lastEstimate===available;
            const next=available<3_500_000 ? probe :
                layered && (available<detailRecovery || !quiet || stale) ? wide : full;
            if(next!==this.budget) this.headroom=0;
            this.budget=next;
        } else if(this.budget!==narrow) {
            if(available<3_000_000) this.budget=probe;
            else if(layered && this.budget===full) this.budget=wide;
        }
    }
    private updateBudget(sample:MediaStats) {
        const {codec,latency,available}=sample;
        if((this.previewing || codec==='AV1') && (!codec || latency==null || available==null)) {
            this.headroom=this.shortfall=this.congested=0;
            return;
        }
        // A nearby relay can have a small uplink. Prefer the preview over a
        // premature 1080p keyframe or a reduced frame rate on that route.
        const limitedAV1=codec==='AV1' && available!=null &&
            available<(this.previewing ? detailRecovery : plans.balanced.bitrate*.7);
        if((this.previewing || codec==='H264' || codec==='AV1') && latency!=null && available!=null && (latency>=30 || limitedAV1)) {
            this.updateRemote(sample,available,latency);
            return;
        }
        this.headroom=this.shortfall=this.congested=0;
        if(codec!=='VP8' || (latency??0)<30 || available==null || available>5_600_000) {
            this.budget=full;
        } else if(available<4_800_000 || this.budget!==full) {
            if(available>=4_000_000) this.budget=medium;
            else if(available<3_500_000 || this.budget===full) this.budget=limited;
        }
    }
    observe(sample:MediaStats): boolean {
        if (this.selected!=='auto') return false;
        const previous=this.target;
        this.restoring720p=false;
        const {loss,latency,available,encodeLoad,cpuLimited,codec,bitrate}=sample;
        if(this.startingAV1 && codec && codec!=='AV1') {
            this.startingAV1=false;
            this.headroom=0;
            this.budget=narrow;
        }
        this.updateBudget(sample);
        if(this.budget!==compact) this.startingAV1=false;
        this.lastEstimate=codec==='AV1' && latency!=null ? available : undefined;
        const constrained=this.budget!==full;
        // A software encoder can miss deadlines before WebRTC reports a CPU limit.
        // Leave headroom for the larger frame size when considering an upgrade.
        const demand=this.reduced || this.previewing ? this.target : plans[this.current];
        const keepingUp=codec==='AV1' && this.previewing && available!=null && bitrate!=null &&
            bitrate>=0 && bitrate*1.2<available && ((sample.fps??0)>=22 || ((sample.fps??0)>0 && bitrate<quietRate));
        const poor=cpuLimited===true || (encodeLoad!=null && encodeLoad>=.55) ||
            (loss!=null && loss>=.06) || (latency!=null && latency>320) ||
            (!keepingUp && available!=null && available<demand.bitrate*(this.budget===compact ? .35 : .7));
        // On a throttled route, first recover to the lower balanced ceiling.
        const balancedThreshold=this.budget===compact ? 800_000 : codec==='AV1' && this.previewing ? 1_950_000 : constrained ? 2_800_000 : 4_200_000;
        const spare=available!=null && available>(this.current==='smooth' ? balancedThreshold : 8_600_000);
        // Even a very high estimate must not skip the AV1 detail recovery checks.
        const waitForDetail=codec==='AV1' && this.current==='balanced' && this.previewing;
        const good=!waitForDetail && spare && (encodeLoad==null || encodeLoad<.30) && latency!=null && latency<150 && (loss==null || loss<.02);
        const busy=codec==='VP8' && (bitrate??0)>=1_200_000 &&
            Math.max(sample.width??0,sample.height??0)>plans.smooth.width &&
            (sample.missingFrames || (constrained && sample.highQuantization));
        this.bad=poor || (this.current==='sharp' && busy) ? this.bad+1:0;
        this.good=good && !poor && !busy && !this.reduced ? this.good+1:0;
        const old=this.current;
        if(this.bad>=2) {
            this.current=old==='sharp' ? 'balanced':'smooth';
            // A slower cadence does not imply the network has recovered.
            this.start(false);
        } else if(this.reduced) {
            // Keep the frame budget during fast motion. A missing rate is not a quiet interval.
            this.motionSamples=!poor && bitrate!=null && bitrate>=0 && bitrate<1_200_000 ? this.motionSamples+1:0;
            if(this.motionSamples>=2 || (codec && codec!=='VP8')) {
                this.reduced=false;
                this.motionSamples=0;
            }
        } else if(this.current==='balanced' && busy) {
            if(constrained || ++this.motionSamples>=2) {
                this.reduced=true;
                this.motionSamples=0;
            }
        } else {
            this.motionSamples=0;
            if(this.good>=5) this.current=old==='smooth' ? 'balanced':'sharp';
        }
        if(this.current!==old) this.good=this.bad=0;
        return previous!==this.target;
    }
}
