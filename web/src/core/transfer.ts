import { sha256 } from '@noble/hashes/sha2';
import { ensure, hex, random, utf8 } from './protocol';

export const chunkSize = 12288;
export const maxFile = 32*1024*1024;
export const maxText = 65536;
const windowSize = 8;

type Kind = 'text'|'file';
export type Offer = {kind:'offer';id:string;type:Kind;name:string;size:number;sha256:string};
export type Signal = Offer | {kind:'accept'|'cancel'|'done';id:string} | {kind:'ack';id:string;next:number};
export type Received = Offer & {data:Uint8Array};
type Progress = Offer & {bytes:number;next:number};
type Sending = Progress & {data:Uint8Array;identifier:Uint8Array;sent:number;accepted:boolean};
type Receiving = Progress & {data?:Uint8Array<ArrayBuffer>};
type Direction='in'|'out';
type Inactivity={deadline:number;timer:ReturnType<typeof setTimeout>};
export type Status = 'sent'|'cancelled'|'damaged'|'timeout'|'busy';

export function safeFilename(name:unknown): name is string {
    return typeof name === 'string' && name.length>0 && name.length<=160 && utf8(name).length<=160 &&
        !/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069\\/:*?"<>|]/.test(name) &&
        !/^[.\s]|[.\s]$/.test(name) && !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(name) &&
        !/^(con|prn|aux|nul|conin\$|conout\$|com\p{N}|lpt\p{N}) *(?:[.]|$)/iu.test(name) &&
        new TextDecoder().decode(utf8(name))===name;
}

function validate(v:Pick<Offer,'type'|'name'|'size'>) {
    ensure(v.type==='file' || (v.type==='text' && v.name==='clipboard.txt'));
    ensure(safeFilename(v.name) && Number.isSafeInteger(v.size) && v.size>0 &&
        v.size<=(v.type==='file'?maxFile:maxText));
}

// Secure contexts use the native digest queue. Embedded browsers may lack Web Crypto.
async function digest(data:Uint8Array<ArrayBuffer>,current:()=>boolean) {
    if(globalThis.crypto?.subtle) {
        const bytes=await crypto.subtle.digest('SHA-256',data);
        return hex(new Uint8Array(bytes));
    }
    const hash=sha256.create();
    try {
        const block=128*1024;
        let start=performance.now();
        for(let offset=0;offset<data.length;offset+=block) {
            if(!current()) return;
            hash.update(data.subarray(offset,offset+block));
            if(performance.now()-start>=5) {
                await new Promise<void>(resolve=>setTimeout(resolve,0));
                start=performance.now();
            }
        }
        return hex(hash.digest());
    } finally { hash.destroy(); }
}
function packet(out:Sending,index:number) {
    const offset=index*chunkSize;
    const chunk=out.data.subarray(offset,offset+chunkSize);
    const bytes=new Uint8Array(21+chunk.length);
    bytes[0]=1;
    bytes.set(out.identifier,1);
    new DataView(bytes.buffer).setUint32(17,index);
    bytes.set(chunk,21);
    return bytes;
}

/** One explicit transfer in each direction. Nothing is written to disk or clipboard by the protocol. */
export class Transfer {
    incoming?:Receiving;
    outgoing?:Sending;
    received?:Received;
    status?:Status;
    private closed=false;
    private preparing?:Uint8Array<ArrayBuffer>;
    private lastUpdate=0;
    private progress() {
        const now=performance.now();
        if(now-this.lastUpdate>=80) {
            this.lastUpdate=now;
            this.changed();
        }
    }
    private waits:Partial<Record<Direction,Inactivity>>={};
    private ignored:string[]=[];
    constructor(private send:(frame:Signal)=>void, private chunk:(data:Uint8Array)=>void,
                private changed:()=>void) {}

    private guard(which:Direction) {
        const deadline=performance.now()+90000;
        const current=this.waits[which];
        if(current) { current.deadline=deadline;return; }
        // Thousands of acknowledgements only advance the deadline. An older
        // timer must never cancel a later transfer in the same direction.
        const check=()=>{
            if(this.closed || this.waits[which]!==wait) return;
            const remaining=wait.deadline-performance.now();
            if(remaining>0) {
                wait.timer=setTimeout(check,Math.ceil(remaining));
                return;
            }
            try { if(which==='in') this.decline(); else this.cancel(); }
            finally { this.status='timeout'; this.changed(); }
        };
        const wait:Inactivity={deadline,timer:setTimeout(check,90000)};
        this.waits[which]=wait;
    }
    private forget(id:string) {
        this.ignored=[id,...this.ignored.slice(0,15)];
        if(this.incoming?.id===id) {
            clearTimeout(this.waits.in?.timer);
            this.waits.in=undefined;
            this.incoming.data?.fill(0);
            this.incoming=undefined;
        }
        if(this.outgoing?.id===id) {
            clearTimeout(this.waits.out?.timer);
            this.waits.out=undefined;
            this.outgoing.data.fill(0);
            this.outgoing=undefined;
        }
    }
    /** Default is a snapshot. The file picker can give up an entire private buffer instead. */
    offer(type:Kind,name:string,data:Uint8Array,ownership:'copy'|'move'='copy'):Promise<void> {
        ensure(!this.closed && !this.preparing && !this.outgoing,'busy');
        validate({type,name,size:data.length});
        let owned:Uint8Array<ArrayBuffer>|undefined;
        if(ownership==='move' && data.buffer instanceof ArrayBuffer && data.byteLength===data.buffer.byteLength &&
           typeof structuredClone==='function') {
            try { owned=new Uint8Array(structuredClone(data.buffer,{transfer:[data.buffer]})); }
            catch { /* Some WebViews cannot transfer an ArrayBuffer. */ }
        }
        owned??=Uint8Array.from(data);
        this.preparing=owned;
        return this.prepare(type,name,owned);
    }
    private async prepare(type:Kind,name:string,data:Uint8Array<ArrayBuffer>) {
        const current=()=>this.preparing===data && !this.closed;
        try {
            const sha256=await digest(data,current);
            if(!current() || !sha256) return;
            const identifier=random(16);
            const offer:Offer={kind:'offer',type,id:hex(identifier),name,size:data.length,sha256};
            this.status=undefined;
            this.preparing=undefined;
            this.outgoing={...offer,identifier,bytes:0,next:0,accepted:false,sent:0,data};
            this.guard('out');
            this.send(offer);
            this.changed();
        } finally {
            if(this.preparing===data) this.discardPending();
        }
    }
    private discardPending() {
        this.preparing?.fill(0);
        this.preparing=undefined;
    }
    signal(v:Signal) {
        ensure(!this.closed && typeof v.id==='string' && /^[a-f0-9]{32}$/.test(v.id));
        if(this.ignored.includes(v.id)) return;
        if(v.kind==='offer') {
            validate(v);
            ensure(typeof v.sha256==='string' && /^[a-f0-9]{64}$/.test(v.sha256));
            ensure(v.id!==this.outgoing?.id && v.id!==this.incoming?.id);
            if(this.incoming || this.received) {
                this.send({kind:'cancel',id:v.id});
                return;
            }
            this.status=undefined;
            // Whitelist fields. No sender can pre-approve its own transfer.
            this.incoming={kind:'offer',id:v.id,type:v.type,name:v.name,size:v.size,sha256:v.sha256,bytes:0,next:0};
            this.guard('in');
        } else if(v.kind==='cancel') {
            if (this.incoming?.id!==v.id && this.outgoing?.id!==v.id) return;
            this.forget(v.id);
            this.status='cancelled';
        } else {
            const out=this.outgoing;
            ensure(out && out.id===v.id);
            if(v.kind==='accept') {
                ensure(!out.accepted);
                out.accepted=true;
                this.pump(out);
            } else if(v.kind==='ack') {
                ensure(out.accepted && Number.isSafeInteger(v.next) && v.next===out.next+1 &&
                    v.next<=out.sent && v.next*chunkSize<out.size);
                out.next=v.next;
                out.bytes=v.next*chunkSize;
                this.pump(out);
                return this.progress();
            } else {
                ensure(v.kind==='done' && out.accepted && out.sent===Math.ceil(out.size/chunkSize) && out.next===out.sent-1);
                this.forget(v.id);
                this.status='sent';
            }
        }
        this.changed();
    }
    private pump(out:Sending) {
        this.guard('out');
        while(!this.closed && this.outgoing===out && out.sent<out.next+windowSize && out.sent*chunkSize<out.size) {
            this.chunk(packet(out,out.sent++));
        }
    }
    accept() {
        const offer=this.incoming;
        ensure(!this.closed && offer && !offer.data);
        offer.data=new Uint8Array(offer.size);
        this.guard('in');
        this.send({kind:'accept',id:offer.id});
        this.changed();
    }
    receive(bytes:Uint8Array) {
        ensure(!this.closed && bytes[0]===1 && bytes.length>21 && bytes.length<=chunkSize+21);
        const id=hex(bytes.subarray(1,17));
        if (this.ignored.includes(id)) return;
        const offer=this.incoming;
        const index=new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength).getUint32(17);
        ensure(offer?.data && offer.id===id && offer.next===index &&
            bytes.length===21+Math.min(chunkSize,offer.size-offer.bytes));
        offer.data.set(bytes.subarray(21),offer.bytes);
        offer.bytes+=bytes.length-21;
        offer.next++;
        if(offer.bytes<offer.size) {
            this.guard('in');
            this.send({kind:'ack',id,next:offer.next});
            return this.progress();
        }
        return this.verify(offer,offer.data);
    }
    private async verify(offer:Receiving,data:Uint8Array<ArrayBuffer>) {
        const current=()=>this.incoming===offer && !this.closed;
        const checksum=await digest(data,current).catch(()=>undefined);
        if(!current()) return;
        const valid=checksum===offer.sha256;
        if(valid) {
            this.received={...offer,data};
            offer.data=undefined;
        } else this.status='damaged';
        this.forget(offer.id);
        this.send({kind:valid?'done':'cancel',id:offer.id});
        this.changed();
    }
    private stop(id?:string) {
        if(this.closed || !id) return;
        this.forget(id);
        this.status='cancelled';
        this.send({kind:'cancel',id});
        this.changed();
    }
    decline() { this.stop(this.incoming?.id); }
    cancel() { this.discardPending(); this.stop(this.outgoing?.id); }
    dismiss() {
        this.received?.data.fill(0);
        this.received=undefined;
        this.changed();
    }
    close() {
        this.closed=true;
        this.discardPending();
        if(this.incoming) this.forget(this.incoming.id);
        if(this.outgoing) this.forget(this.outgoing.id);
        this.received?.data.fill(0);
        this.received=undefined;
    }
}
