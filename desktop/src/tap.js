'use strict';
// Loaded exclusively by the packaged controller's authorized output loopback stream.
class OutputTap extends AudioWorkletProcessor {
    constructor() {
        super();
        this.bytes=new Uint8Array(640);
        this.view=new DataView(this.bytes.buffer);
        this.offset=0;
        this.remaining=50;
        this.audible=false;
    }
    process(inputs) {
        const channels=inputs[0];
        if (!channels?.length) return true;
        for (let i=0; i<channels[0].length; i++) {
            let sample=0;
            for (const channel of channels) sample+=channel[i];
            const mono=Math.max(-1,Math.min(1,sample/channels.length));
            const value=Math.round(mono*32767);
            if(value!==0) this.audible=true;
            this.view.setInt16(2*this.offset++,value,true);
            if (this.offset===320) {
                // Match the output monitor's warmup and trailing silence.
                if(this.audible || this.remaining) {
                    this.port.postMessage(this.bytes);
                    this.remaining=this.audible?5:this.remaining-1;
                }
                this.offset=0;
                this.audible=false;
            }
        }
        // The output remains silent. This graph never replays audio on the host.
        return true;
    }
}
registerProcessor('foldreach-output',OutputTap);
