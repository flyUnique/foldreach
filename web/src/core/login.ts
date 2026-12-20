import { concat, ensure, utf8 } from './protocol';

export function validCredential(value: string): boolean {
    return !!value && !value.includes('\0') && utf8(value).length <= 63;
}

/** Filter the server greeting before handing it to the embedded client. No legacy or unauthenticated login. */
export class ARDHandshake {
    private stage: 'greeting' | 'security' | 'parameters' | 'ard' = 'greeting';
    private buffered = new Uint8Array();
    feed(data: Uint8Array): Uint8Array[] {
        if (this.stage === 'ard') return [data];
        const output: Uint8Array[] = [];
        this.buffered = concat(this.buffered,data);
        if (this.stage === 'greeting') {
            if (this.buffered.length < 12) return output;
            const greeting = this.buffered.slice(0,12);
            ensure(/^RFB 003\.(889|008|007)\n$/.test(new TextDecoder().decode(greeting)), 'screenSharing');
            output.push(greeting);
            this.buffered = this.buffered.slice(12);
            this.stage = 'security';
        }
        if (this.stage === 'security' && this.buffered.length) {
            const n = this.buffered[0];
            ensure(n > 0,'signIn');
            if (this.buffered.length < n + 1) return output;
            ensure(this.buffered.subarray(1,n+1).includes(30),'signIn');
            output.push(Uint8Array.of(1,30));
            this.buffered = this.buffered.slice(n+1);
            this.stage = 'parameters';
        }
        if (this.stage === 'parameters' && this.buffered.length >= 4) {
            // Reject unreasonable DH sizes before the client allocates buffers or computes a shared key.
            const header = new DataView(this.buffered.buffer,this.buffered.byteOffset,4);
            const size = header.getUint16(2);
            ensure(header.getUint16(0) > 1 && size >= 64 && size <= 512,'signIn');
            output.push(this.buffered);
            this.buffered = new Uint8Array();
            this.stage = 'ard';
        }
        return output;
    }
}

/** Limit outstanding writes independently of WebRTC flow control. Websock reuses its send buffer. */
export class SegmentWindow {
    private pending: Uint8Array[] = [];
    private outstanding = 0;
    private closed = false;
    constructor(private readonly send: (data: Uint8Array) => void) {}
    write(data: Uint8Array): void {
        ensure(!this.closed && data.length > 0 && this.pending.length + Math.ceil(data.length/16384) <= 32);
        for (let i=0; i<data.length; i+=16384) {
            this.pending.push(Uint8Array.from(data.subarray(i,i+16384)));
        }
        this.flush();
    }
    private flush(): void {
        while (this.outstanding < 12 && this.pending.length) {
            this.outstanding++;
            this.send(this.pending.shift()!);
        }
    }
    acknowledge(): void {
        ensure(!this.closed && this.outstanding > 0);
        this.outstanding--;
        this.flush();
    }
    close(): void {
        this.closed = true;
        this.pending = [];
    }
}
