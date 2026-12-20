import type { AudioFormat } from '../core/audio';
import { Feature } from '../core/features';
import { Fields, Reason, ensure, reason } from '../core/protocol';
import { Quality } from '../core/quality';
import { Signal, Transfer } from '../core/transfer';
import { Dimensions, size } from '../platform/desktop';
import { SoundOutput } from '../platform/sound';

export interface Target {
    send(frame:Fields):void;
    chunk(data:Uint8Array):void;
    fail(reason:Reason):void;
    change():void;
    switchDisplay(index:number):Promise<Dimensions>;
    resize(size:Dimensions):void;
    quality(profile:unknown):void;
    audio(enable:boolean,opus:boolean):Promise<AudioFormat>;
}

/** Data-channel extensions exist only during an authenticated desktop, never during login. */
export class LiveTools {
    readonly transfer?:Transfer;
    private dimensions!:Dimensions;
    count=1;
    index=0;
    profile:Quality='auto';
    audio=false;
    opus=false;
    audioFailed=false;
    private output?:SoundOutput;
    private pendingDisplay?:number;
    private pendingAudio?:boolean;
    private screenTimer?:ReturnType<typeof setTimeout>;
    private audioTimer?:ReturnType<typeof setTimeout>;
    private closed=false;
    private started=false;

    constructor(readonly hosting:boolean,readonly extras:readonly Feature[],private target:Target) {
        if(this.has('transfer')) {
            this.transfer=new Transfer(signal=>this.send(signal),bytes=>{
                if(this.closed) return;
                try {target.chunk(bytes);} catch {target.fail('closed');}
            },()=>{if(!this.closed) target.change();});
        }
    }
    has(feature:Feature):boolean { return this.extras.includes(feature); }
    get switching() { return this.pendingDisplay!==undefined; }
    get changingAudio() { return this.pendingAudio!==undefined; }
    private send(frame:Fields) {
        if(this.closed) return;
        try { this.target.send(frame); } catch { this.target.fail('closed'); }
    }
    start(current:Dimensions,count:number) {
        ensure(!this.closed && !this.started && Number.isInteger(count) && count>=1 && count<=64);
        this.started=true;
        this.dimensions=current;
        if(this.has('display')) {
            if(this.hosting) this.count=count;
            else this.send({kind:'query'});
        }
    }
    private report() {
        this.send({kind:'displays',index:this.index,count:this.count,...this.dimensions});
    }
    receive(frame:Fields) {
        ensure(this.started && !this.closed);
        const {kind,index,count,width,height,profile,enabled,codec}=frame;
        switch(kind) {
        case 'offer':case 'accept':case 'cancel':case 'ack':case 'done':
            ensure(this.transfer);
            return this.transfer.signal(frame as Signal);
        case 'query':
            ensure(this.hosting && this.has('display') && !this.switching);
            this.report();
            break;
        case 'displays':
            ensure(!this.hosting && this.has('display') && typeof count==='number' &&
                Number.isInteger(count) && count>0 && count<=64 && index===(this.pendingDisplay??this.index) && index<count);
            this.dimensions=size(width,height);
            this.count=count;
            this.index=index;
            this.pendingDisplay=undefined;
            clearTimeout(this.screenTimer);
            this.target.resize(this.dimensions);
            break;
        case 'switchDisplay':
            ensure(this.hosting && this.canSwitch(index));
            this.waitDisplay(index);
            void this.target.switchDisplay(index).then(dimensions=>{
                if(this.closed) return;
                clearTimeout(this.screenTimer);
                this.index=index;
                this.dimensions=dimensions;
                this.pendingDisplay=undefined;
                this.report();
                this.target.change();
            }).catch(error=>{ if(!this.closed) this.target.fail(reason(error,'media')); });
            break;
        case 'quality':
            ensure(this.hosting && this.has('quality') &&
                (profile==='smooth' || profile==='sharp' || profile==='balanced' || profile==='auto'));
            this.target.quality(profile);
            this.profile=profile;
            break;
        case 'audio':
            ensure(this.has('audioPCM') && typeof enabled==='boolean' &&
                (codec===undefined || (enabled && codec==='opus')));
            if(this.hosting) {
                ensure(!this.switching && !this.changingAudio && enabled!==this.audio);
                this.waitAudio(enabled);
                void this.target.audio(enabled,codec==='opus').then(format=>{
                    if(this.closed) return;
                    ensure(format!=='opus' || codec==='opus');
                    this.setAudio(!!format,format==='opus');
                    this.send({kind:'audio',enabled:!!format,...(this.opus?{codec:'opus'}:{})});
                    this.target.change();
                }).catch(()=>{ if(!this.closed) this.target.fail('media'); });
            } else {
                ensure(this.changingAudio && (enabled===this.pendingAudio || !enabled));
                ensure(!codec || this.output?.opus);
                this.setAudio(enabled,codec==='opus');
            }
            break;
        default: ensure(false);
        }
        if(!this.closed) this.target.change();
    }
    binary(data:Uint8Array) {
        ensure(this.started && !this.closed);
        if(data[0]===1) {
            ensure(this.transfer);
            void this.transfer.receive(data);
        } else {
            ensure((data[0]===2 || (data[0]===3 && this.opus)) &&
                !this.hosting && this.has('audioPCM') && this.audio && this.output);
            if(this.pendingAudio!==false) this.output.play(data);
        }
    }
    selectQuality(profile:Quality) {
        if(this.closed || this.hosting || !this.has('quality') || this.profile===profile) return;
        this.profile=profile;
        this.send({kind:'quality',profile});
        this.target.change();
    }
    private canSwitch(index:unknown):index is number {
        return this.has('display') && !this.switching && !this.changingAudio && typeof index==='number' &&
            Number.isInteger(index) && index!==this.index && index>=0 && index<this.count;
    }
    private waitDisplay(index:number) {
        this.pendingDisplay=index;
        this.screenTimer=setTimeout(()=>this.target.fail('media'),15000);
    }
    selectDisplay(index:number) {
        if(this.closed || this.hosting || !this.canSwitch(index)) return;
        this.waitDisplay(index);
        this.send({kind:'switchDisplay',index});
        this.target.change();
    }
    private waitAudio(enabled:boolean) {
        this.pendingAudio=enabled;
        this.audioTimer=setTimeout(()=>this.target.fail('media'),15000);
    }
    private setAudio(active:boolean,opus=false) {
        clearTimeout(this.audioTimer);
        this.audioFailed=this.pendingAudio===true && !active;
        this.pendingAudio=undefined;
        this.audio=active;
        this.opus=opus;
        if(!opus) this.output?.usePCM();
        if(!active) { this.output?.close();this.output=undefined; }
    }
    async toggleSound() {
        if(this.closed || this.hosting || !this.has('audioPCM') || this.changingAudio || this.switching) return;
        this.waitAudio(!this.audio);
        this.target.change();
        try {
            if(!this.audio) {
                const output=this.output=new SoundOutput(()=>{ if(!this.closed) this.target.fail('media'); });
                await output.open();
                if(this.closed || this.output!==output) return;
            }
            this.send({kind:'audio',enabled:!this.audio,...(!this.audio && this.output?.opus?{codec:'opus'}:{})});
        } catch {
            if(!this.closed) { this.setAudio(false);this.target.change(); }
        }
    }
    close() {
        this.closed=true;
        clearTimeout(this.screenTimer);
        clearTimeout(this.audioTimer);
        this.transfer?.close();
        this.output?.close();
        this.output=undefined;
        this.audio=false;
        this.opus=false;
    }
}
