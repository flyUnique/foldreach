import { Access, Input, ensure, validInput } from '../core/protocol';
import { captureSize, plans } from '../core/quality';
import type { AudioFormat } from '../core/audio';
import { SystemSound } from './sound';
import { invoke, isNative, onNative, ticket } from './bridge';

export type Dimensions = {width: number; height: number};
export function size(width: unknown, height: unknown): Dimensions {
    ensure([width,height].every(v => typeof v === 'number' && Number.isInteger(v) && v > 0 && v <= 32768));
    return {width:width as number,height:height as number};
}

/** The shell pins each ticket to one explicitly permitted display. Only an active control session can post input. */
export class Desktop {
    private id = ticket();
    private stream?: MediaStream;
    private pixels:Dimensions=plans.sharp;
    private sound?: SystemSound;
    private active = false;
    private loopback=false;
    count=1;
    private closed = false;
    private inflight = 0;
    private unsubscribe: () => void;
    constructor(private readonly fail: () => void,activity:(idle:boolean)=>void) {
        const failed=onNative('desktop:' + this.id, () => { if (!this.closed) fail(); });
        const changed=onNative('activity:' + this.id,idle=>{
            if(!this.closed && this.stream && typeof idle==='boolean') activity(idle);
        });
        this.unsubscribe=()=>{failed();changed();};
    }
    async prepare(control:boolean,index=0,displays=false,audio=false): Promise<Dimensions> {
        ensure(!this.closed && isNative(),'permission');
        const {width,height,count,loopback,scaleFactor} = await invoke<Dimensions & {count?:number;loopback?:boolean;scaleFactor?:number}>(
            'prepare',{session:this.id,control,index,displays,audio});
        this.count=count??1;
        this.loopback=!!loopback && audio;
        ensure(!this.closed,'closed');
        const display=size(width,height);
        this.pixels=captureSize(width,height,scaleFactor);
        return display;
    }
    async start(mode: Access): Promise<MediaStreamTrack> {
        ensure(!this.closed && !this.stream,'closed');
        await invoke('capture',{session:this.id},36000);
        ensure(!this.closed,'closed');
        const source = await navigator.mediaDevices.getDisplayMedia({
            video:{frameRate:{ideal:30,max:30},width:{ideal:this.pixels.width},height:{ideal:this.pixels.height}},audio:this.loopback
        });
        if (this.closed) {
            source.getTracks().forEach(t => t.stop());
            ensure(false,'closed');
        }
        this.stream = source;
        for(const t of source.getAudioTracks()) t.enabled=false;
        const [track] = source.getVideoTracks();
        ensure(track,'media');
        track.onended = () => { if (!this.closed) this.fail(); };
        await invoke('activate',{session:this.id});
        ensure(!this.closed,'closed');
        this.active = mode === 'control';
        return track;
    }
    async audio(enabled:boolean,opus:boolean,send:(data:Uint8Array)=>void,failed:()=>void):Promise<AudioFormat> {
        this.sound?.close();
        this.sound=undefined;
        if(!enabled) return false;
        ensure(this.active && !this.closed && this.stream,'permission');
        const track=this.stream.getAudioTracks()[0];
        ensure(!this.loopback || track,'media');
        const sound=this.sound=new SystemSound(this.id,track,send,failed);
        try { return await sound.start(opus); }
        catch(error) { sound.close();throw error; }
    }
    apply(input: Input): void {
        if (!this.active || this.closed || !validInput(input)) return;
        if (this.inflight >= 128) { this.fail(); return; }
        this.inflight++;
        void invoke('input',{session:this.id,input},3000).catch(() => {
            if (!this.closed) this.fail();
        }).finally(() => this.inflight--);
    }
    async close(): Promise<void> {
        if (this.closed) return;
        this.closed = true;
        this.active = false;
        this.sound?.close();
        this.sound=undefined;
        this.unsubscribe();
        for(const track of this.stream?.getTracks()??[]) {
            track.onended=null;
            track.stop();
            this.stream?.removeTrack(track);
        }
        this.stream=undefined;
        await invoke('stop',{session:this.id}).catch(() => {});
    }
}
