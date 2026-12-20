import { bufferView, concat, ensure, from64 } from '../core/protocol';
import { SilenceGate, validOpus } from '../core/audio';
import { invoke, onNative } from './bridge';

const format={codec:'opus',sampleRate:16000,numberOfChannels:1};
const encoding={...format,bitrate:40000};

/** Bounded, in-memory playback. Only a viewer click constructs a sink. */
export class SoundOutput {
    private readonly context=new AudioContext({latencyHint:'interactive'});
    private decoder?:AudioDecoder;
    private head=0;
    private timestamp=0;
    private closed=false;
    private readonly sources=new Set<AudioBufferSourceNode>();
    constructor(private failed:()=>void) {}
    get opus() { return this.decoder?.state==='configured'; }
    async open() {
        await this.context.resume();
        if(this.closed || typeof AudioDecoder!=='function' || typeof EncodedAudioChunk!=='function') return;
        try {
            const {supported}=await AudioDecoder.isConfigSupported(format);
            if(!supported || this.closed) return;
            const decoder=this.decoder=new AudioDecoder({
                output:frame=>{
                    try {
                        if(this.closed || decoder!==this.decoder || this.full) return;
                        ensure(frame.numberOfChannels===1 && frame.numberOfFrames*50===frame.sampleRate);
                        const buffer=this.context.createBuffer(1,frame.numberOfFrames,frame.sampleRate);
                        frame.copyTo(buffer.getChannelData(0),{planeIndex:0,format:'f32-planar'});
                        this.schedule(buffer);
                    } catch { if(!this.closed) this.failed(); }
                    finally { frame.close(); }
                },
                error:()=>{ if(!this.closed && decoder===this.decoder) this.failed(); }
            });
            decoder.configure(format);
        } catch { this.usePCM(); }
    }
    usePCM() {
        const previous=this.decoder;
        this.decoder=undefined;
        if(previous && previous.state!=='closed') previous.close();
    }
    private get full() {
        return this.closed || this.context.state!=='running' || this.head>this.context.currentTime+.20;
    }
    play(frame:Uint8Array) {
        if(frame[0]===3) {
            const bytes=frame.subarray(1);
            ensure(this.decoder && validOpus(bytes));
            if(this.full || this.decoder.decodeQueueSize>=8) return;
            this.decoder.decode(new EncodedAudioChunk({type:'key',timestamp:this.timestamp,data:bufferView(bytes)}));
            this.timestamp+=20000;
            return;
        }
        ensure(frame.length===641 && frame[0]===2);
        if(this.full) return;
        const samples=new DataView(frame.buffer,frame.byteOffset+1,640);
        const buffer=this.context.createBuffer(1,320,16000);
        const values=buffer.getChannelData(0);
        for(let i=0;i<320;i++) values[i]=samples.getInt16(i*2,true)/32768;
        this.schedule(buffer);
    }
    private schedule(buffer:AudioBuffer) {
        const context=this.context;
        const source=context.createBufferSource();
        source.buffer=buffer;
        source.connect(context.destination);
        this.sources.add(source);
        source.onended=()=>{source.disconnect();this.sources.delete(source);};
        const at=this.head>context.currentTime ? this.head:context.currentTime+.045;
        source.start(at);
        this.head=at+.02;
    }
    close() {
        if(this.closed) return;
        this.closed=true;
        this.usePCM();
        for(const source of this.sources) {
            source.onended=null;
            source.disconnect();
        }
        this.sources.clear();
        void this.context.close().catch(()=>{});
    }
}

/** Only a preauthorized screen stream or the local output monitor can supply sound. */
export class SystemSound {
    private source?:AudioContext;
    private tap?:AudioWorkletNode;
    private input?:MediaStreamAudioSourceNode;
    private encoder?:AudioEncoder;
    private timestamp=0;
    private silence=new SilenceGate();
    private detach?:()=>void;
    private closed=false;
    private live=false;
    constructor(private id:string,private track:MediaStreamTrack|undefined,
                private deliver:(sound:Uint8Array)=>void,private failed:()=>void) {}

    private async prepareEncoder() {
        if(typeof AudioEncoder!=='function' || typeof AudioData!=='function') return;
        try {
            const {supported}=await AudioEncoder.isConfigSupported(encoding);
            if(!supported || this.closed) return;
            const codec=this.encoder=new AudioEncoder({
                output:chunk=>{
                    if(this.closed || !this.live || this.encoder!==codec) return;
                    if(chunk.byteLength>1276) { this.usePCM();return; }
                    const bytes=new Uint8Array(1+chunk.byteLength);
                    chunk.copyTo(bytes.subarray(1));
                    if(!validOpus(bytes.subarray(1))) { this.usePCM();return; }
                    bytes[0]=3;
                    this.deliver(bytes);
                },
                error:()=>{if(this.encoder===codec) this.usePCM();}
            });
            codec.configure(encoding);
        } catch { this.usePCM(); }
    }
    private usePCM() {
        const previous=this.encoder;
        this.encoder=undefined;
        if(previous && previous.state!=='closed') previous.close();
    }
    async start(opus:boolean):Promise<'pcm'|'opus'> {
        if(opus) await this.prepareEncoder();
        ensure(!this.closed,'closed');
        if(this.track) {
            const context=this.source=new AudioContext({sampleRate:16000});
            await context.audioWorklet.addModule('./tap.js');
            ensure(!this.closed && context.sampleRate===16000 && this.track.readyState==='live','media');
            const tap=this.tap=new AudioWorkletNode(context,'foldreach-output',{numberOfInputs:1,numberOfOutputs:1,outputChannelCount:[1]});
            tap.port.onmessage=({data})=>this.push(data);
            tap.onprocessorerror=()=>{ if(!this.closed) this.failed(); };
            this.track.enabled=true;
            this.track.onended=()=>{ if(!this.closed) this.failed(); };
            this.input=context.createMediaStreamSource(new MediaStream([this.track]));
            this.input.connect(tap).connect(context.destination);
            await context.resume();
        } else {
            this.detach=onNative('audio:'+this.id,value=>{
                if(this.closed) return;
                try { this.push(from64(value,640)); } catch { this.failed(); }
            });
            await invoke('sound',{session:this.id,enabled:true});
        }
        ensure(!this.closed,'closed');
        this.live=true;
        return this.encoder?'opus':'pcm';
    }
    private push(data:unknown) {
        if(this.closed || !this.live) return;
        if(!(data instanceof Uint8Array) || data.length!==640) { this.failed();return; }
        if(!this.silence.admit(data)) return;
        if(this.encoder) {
            if(this.encoder.encodeQueueSize>=8) return;
            try {
                const audio=new AudioData({format:'s16',sampleRate:16000,numberOfChannels:1,numberOfFrames:320,
                    timestamp:this.timestamp,data:bufferView(data)});
                try { this.encoder.encode(audio); }
                finally { audio.close(); }
                this.timestamp+=20000;
                return;
            } catch { this.usePCM(); }
        }
        this.deliver(concat(Uint8Array.of(2),data));
    }
    close() {
        if(this.closed) return;
        this.closed=true;
        this.usePCM();
        this.detach?.();
        this.detach=undefined;
        this.input?.disconnect();
        this.input=undefined;
        if(this.tap) {
            this.tap.port.onmessage=null;
            this.tap.port.close();
            this.tap.onprocessorerror=null;
            this.tap.disconnect();
            this.tap=undefined;
        }
        if(this.track) { this.track.enabled=false; this.track.onended=null; }
        else void invoke('sound',{session:this.id,enabled:false}).catch(()=>{});
        void this.source?.close().catch(()=>{});
        this.source=undefined;
    }
}
