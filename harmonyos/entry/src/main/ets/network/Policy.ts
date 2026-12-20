const label = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;

export function validTarget(kind: string, target: string): boolean {
    const pieces = target.split('.');
    if (kind === 'mesh') {
        return pieces.length >= 2 && target.length <= 253 && /^[a-z]/.test(pieces[pieces.length - 1]) &&
            pieces.every((part: string): boolean => label.test(part));
    }
    if (kind !== 'lan' || pieces.length !== 4 ||
        !pieces.every((part: string): boolean => /^(0|[1-9][0-9]{0,2})$/.test(part) && Number(part) <= 255)) return false;
    const a = Number(pieces[0]);
    const b = Number(pieces[1]);
    return a === 10 || a === 172 && b >= 16 && b <= 31 || a === 192 && b === 168 || a === 100 && b >= 64 && b <= 127;
}

export class Frames {
    private prefix: Uint8Array = new Uint8Array(4);
    private current: Uint8Array = this.prefix;
    private used: number = 0;
    private total: number = 0;
    private count: number = 0;
    private receive: (data: Uint8Array) => void;

    constructor(receive: (data: Uint8Array) => void) { this.receive = receive; }

    feed(chunk: ArrayBuffer): void {
        const next = new Uint8Array(chunk);
        let start = 0;
        while (start < next.length) {
            const n = Math.min(this.current.length - this.used, next.length - start);
            this.current.set(next.subarray(start, start + n), this.used);
            this.used += n;
            start += n;
            if (this.used < this.current.length) break;
            this.used = 0;
            if (this.current === this.prefix) {
                const size = new DataView(this.prefix.buffer).getUint32(0, false);
                this.total += size;
                this.count++;
                if (size < 1 || size > 262144 || this.total > 524288 || this.count > 8) throw new Error('invalid');
                this.current = new Uint8Array(size);
            } else {
                const data = this.current;
                this.current = this.prefix;
                this.receive(data);
            }
        }
    }
}

// Only parse the typed dNSName extension from a leaf already verified by the system TLS stack.
class Element {
    readonly bytes: Uint8Array;
    offset: number = 0;
    constructor(bytes: Uint8Array) { this.bytes = bytes; }
    get tag(): number { return this.bytes[this.offset]; }
    get end(): boolean { return this.offset === this.bytes.length; }
    read(tag: number): Uint8Array {
        if (this.offset + 2 > this.bytes.length || this.bytes[this.offset++] !== tag) throw new Error('invalid');
        let length = this.bytes[this.offset++];
        if (length >= 128) {
            const size = length - 128;
            if (size < 1 || size > 3 || this.offset + size > this.bytes.length || this.bytes[this.offset] === 0) {
                throw new Error('invalid');
            }
            length = 0;
            for (let i = 0; i < size; i++) length = length * 256 + this.bytes[this.offset++];
            if (length < 128) throw new Error('invalid');
        }
        this.offset += length;
        if (this.offset > this.bytes.length) throw new Error('invalid');
        return this.bytes.subarray(this.offset - length, this.offset);
    }
    sequence(): Element { return new Element(this.read(48)); }
}

function matches(bytes: Uint8Array, host: string): boolean {
    if (bytes.length > 253) return false;
    let name = '';
    for (let i = 0; i < bytes.length; i++) {
        if (bytes[i] < 33 || bytes[i] > 126) return false;
        name += String.fromCharCode(bytes[i]);
    }
    name = name.toLowerCase();
    if (!name.startsWith('*.')) return name === host;
    const suffix = name.substring(2);
    return validTarget('mesh', suffix) && host.substring(host.indexOf('.') + 1) === suffix;
}

export function checkDNS(der: Uint8Array, host: string): boolean {
    if (!validTarget('mesh', host) || der.length > 65536) return false;
    try {
        const encoded = new Element(der);
        const cert = encoded.sequence();
        const tbs = cert.sequence();
        cert.read(48);
        cert.read(3);
        if (!cert.end || !encoded.end) return false;
        if (tbs.tag === 160) tbs.read(160);
        tbs.read(2);
        for (let i = 0; i < 5; i++) tbs.read(48);
        if (tbs.tag === 129) tbs.read(129);
        if (tbs.tag === 130) tbs.read(130);
        const wrapper = new Element(tbs.read(163));
        const list = wrapper.sequence();
        if (!tbs.end || !wrapper.end) return false;
        let present = false;
        let match = false;
        while (!list.end) {
            const item = list.sequence();
            const oid = item.read(6);
            if (item.tag === 1) item.read(1);
            const value = item.read(4);
            if (!item.end) return false;
            if (oid.length !== 3 || oid[0] !== 85 || oid[1] !== 29 || oid[2] !== 17) continue;
            if (present) return false;
            present = true;
            const names = new Element(value);
            const entries = names.sequence();
            if (!names.end) return false;
            while (!entries.end) {
                const type = entries.tag;
                const data = entries.read(type);
                if (type === 130 && matches(data, host)) match = true;
            }
        }
        return match;
    } catch (_) { return false; }
}
