export type AudioFormat='opus'|'pcm'|false;

/** Exactly one mono 20 ms frame per packet, RFC 6716 sections 3.1 and 3.2.1. */
export function validOpus(bytes:Uint8Array):boolean {
    if(!bytes.length || bytes.length>1276 || (bytes[0]&7)!==0) return false;
    const mode=bytes[0]>>3;
    if(mode<12) return mode%4===1;
    return mode<16 ? mode%2===1 : mode%4===3;
}

/** Flush 100 ms at the end of sound. Preserve every nonzero sample. */
export class SilenceGate {
    private remaining=5;
    admit(pcm:Uint8Array):boolean {
        if(pcm.length!==640) return false;
        if(pcm.some(value=>value!==0)) { this.remaining=5;return true; }
        if(!this.remaining) return false;
        this.remaining--;
        return true;
    }
}
