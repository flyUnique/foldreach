/** One opaque transfer. Only the OS picker may return a destination. */
export class SaveJob {
    id: string;
    name: string;
    data: Uint8Array;
    private used: number = 0;
    private sealed: boolean = false;

    constructor(id: string, name: string, size: number) {
        if (typeof id !== 'string' || !/^[a-f0-9]{32}$/.test(id) || typeof name !== 'string' ||
            name.length === 0 || name.length > 160 || !Number.isInteger(size) || size <= 0 || size > 33554432 ||
            /[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069\\/:*?"<>|]|^[.\s]|[.\s]$/.test(name) ||
            /^(con|prn|aux|nul|conin\$|conout\$|com[0-9]|lpt[0-9]) *(?:[.]|$)/i.test(name)) throw new Error('invalid');
        this.id = id;
        this.name = name;
        this.data = new Uint8Array(size);
    }

    append(id: string, offset: number, bytes: Uint8Array): void {
        if (id !== this.id || this.sealed || offset !== this.used || bytes.length === 0 ||
            bytes.length > 196608 || bytes.length > this.data.length - this.used) throw new Error('invalid');
        this.data.set(bytes, offset);
        this.used += bytes.length;
    }

    seal(id: string): Uint8Array {
        if (id !== this.id || this.sealed || this.used !== this.data.length) throw new Error('invalid');
        this.sealed = true;
        return this.data;
    }

    clear(): void { this.sealed = true; this.data.fill(0); }
}
