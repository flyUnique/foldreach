import { fileIo, picker } from '@kit.CoreFileKit';
import { SaveJob } from './storage/SaveJob';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { webview } from '@kit.ArkWeb';
import { DeviceStore } from './storage/DeviceStore';
import { Transport } from './network/Transport';

export const ROOT = 'https://app.foldreach.invalid/';
export const HOME = ROOT + 'index.html';

interface Route {
    kind: string;
    address: string;
}

interface Request {
    id: string;
    op: string;
    socket: string;
    route: Route;
    book: string;
    previous: number;
    data: string;
    fileID: string;
    name: string;
    offset: number;
    size: number;
}

interface Info {
    platform: string;
    host: boolean;
    unlocked: boolean;
    canControl: boolean;
    camera: boolean;
    addresses: string[];
}

type Value = Info | string | boolean | null;

interface Reply {
    topic?: string;
    id?: string;
    ok?: boolean;
    value?: Value;
    reason?: string;
}

function canScan(): boolean {
    return deviceInfo.deviceType !== '2in1' && canIUse('SystemCapability.Multimedia.Scan.ScanBarcode');
}

/** Only postMessage is exposed to the bundled client. Replies contain base64-encoded JSON, never code. */
export class Bridge {
    private context: common.UIAbilityContext;
    private controller: webview.WebviewController;
    private store: DeviceStore;
    private encoder: util.TextEncoder = new util.TextEncoder();
    private codec: util.Base64Helper = new util.Base64Helper();
    private connections: Map<string, Transport> = new Map();
    private active: boolean = true;
    private closed: boolean = false;
    private scanning: boolean = false;
    private document?: SaveJob;
    private choosing: boolean = false;
    private expiry: number = -1;

    constructor(context: common.UIAbilityContext, controller: webview.WebviewController) {
        this.context = context;
        this.controller = controller;
        this.store = new DeviceStore(context);
    }

    private trusted(): boolean {
        try { return !this.closed && this.controller.getUrl() === HOME; } catch (_) { return false; }
    }

    private reply(message: Reply): void {
        if (!this.trusted()) return;
        const data = this.codec.encodeToStringSync(this.encoder.encodeInto(JSON.stringify(message)));
        this.controller.runJavaScript("window.foldreachReceive('" + data + "')").catch(() => {});
    }

    private async scan(): Promise<string> {
        if (!this.active || this.scanning || !canScan()) throw new Error('scan');
        this.scanning = true;
        try {
            if (canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
                const options: scanBarcode.ScanOptions = { scanTypes: [scanCore.ScanType.QR_CODE], enableAlbum: true };
                const result = await scanBarcode.startScanForResult(this.context, options);
                const value = result.originalValue;
                if (!value || value.length > 1536 || !value.startsWith('foldreach:1:')) throw new Error('scan');
                return value;
            }
            throw new Error('scan');
        } catch (error) {
            if ((error as BusinessError).code === 1000500002) return '';
            throw new Error('scan');
        } finally { this.scanning = false; }
    }

    private async open(id: string, route: Route): Promise<void> {
        if (this.connections.has(id) || this.connections.size >= 4 || !route ||
            typeof route.kind !== 'string' || typeof route.address !== 'string') throw new Error('invalid');
        const topic = 'wire:' + id;
        const link: Transport = new Transport((bytes: Uint8Array) => {
            if (this.connections.get(id) === link && this.active) {
                this.reply({ topic: topic, value: this.codec.encodeToStringSync(bytes) });
            }
        }, () => {
            if (this.connections.get(id) !== link) return;
            this.connections.delete(id);
            this.reply({ topic: topic, value: null });
        });
        this.connections.set(id, link);
        await link.open(route.kind, route.address.toLowerCase());
    }

    private clearDocument(): void {
        clearTimeout(this.expiry);
        this.expiry = -1;
        this.document?.clear();
        this.document = undefined;
        this.choosing = false;
    }

    private async save(request: Request): Promise<boolean> {
        if (request.op === 'saveCancel') {
            if (this.document?.id === request.fileID) this.clearDocument();
            return true;
        }
        if (!this.active || this.closed) throw new Error('closed');
        if (request.op === 'saveStart') {
            if (this.document || typeof request.name !== 'string' || this.encoder.encodeInto(request.name).length > 160) {
                throw new Error('invalid');
            }
            this.document = new SaveJob(request.fileID, request.name, request.size);
            this.expiry = setTimeout(() => this.clearDocument(), 175000);
            return true;
        }
        const job = this.document;
        if (!job || this.choosing || job.id !== request.fileID) throw new Error('invalid');
        if (request.op === 'saveChunk') {
            if (typeof request.data !== 'string' || request.data.length > 262144) throw new Error('invalid');
            const bytes = this.codec.decodeSync(request.data);
            try {
                if (this.codec.encodeToStringSync(bytes) !== request.data) throw new Error('invalid');
                job.append(request.fileID, request.offset, bytes);
            } finally { bytes.fill(0); }
            return true;
        }
        if (request.op !== 'saveFinish') throw new Error('invalid');
        const complete = job.seal(request.fileID);
        this.choosing = true;
        try {
            const destination = new picker.DocumentViewPicker(this.context);
            const options = new picker.DocumentSaveOptions();
            options.newFileNames = [job.name];
            const selected = await destination.save(options);
            if (this.document !== job || !this.trusted() || selected.length !== 1) return false;
            const file = await fileIo.open(selected[0], fileIo.OpenMode.WRITE_ONLY);
            try {
                const info = await fileIo.stat(file.fd);
                if (info.size !== 0 || this.document !== job || !this.trusted()) throw new Error('invalid');
                try {
                    const n = await fileIo.write(file.fd, complete.buffer);
                    if (n !== complete.length || this.document !== job) throw new Error('storage');
                    await fileIo.fsync(file.fd);
                } catch (_) {
                    await fileIo.truncate(file.fd, 0);
                    throw new Error('storage');
                }
            } finally { await fileIo.close(file); }
            return true;
        } catch (_) {
            throw new Error('storage');
        } finally { if (this.document === job) this.clearDocument(); }
    }

    private async handle(request: Request): Promise<Value> {
        if (request.op === 'info') {
            const info: Info = { platform: 'harmonyos', host: false, unlocked: true, canControl: false,
                addresses: [], camera: canScan() };
            return info;
        }
        if (request.op === 'readBook') return this.store.read();
        if (request.op === 'writeBook') {
            await this.store.write(request.book, request.previous);
            return null;
        }
        if (request.op === 'scan') return this.scan();
        if (request.op === 'saveStart' || request.op === 'saveChunk' || request.op === 'saveFinish' ||
            request.op === 'saveCancel') return this.save(request);
        const id = request.socket;
        if (typeof id !== 'string' || !/^[0-9a-f]{32}$/.test(id)) throw new Error('invalid');
        if (request.op === 'close') {
            this.connections.get(id)?.close();
            return null;
        }
        if (!this.active) throw new Error('closed');
        if (request.op === 'open') {
            await this.open(id, request.route);
            return null;
        }
        const link = this.connections.get(id);
        if (request.op === 'write' && link && typeof request.data === 'string' && request.data.length <= 349528) {
            await link.send(this.codec.decodeSync(request.data));
            return null;
        }
        throw new Error('invalid');
    }

    postMessage(payload: string): void {
        if (typeof payload !== 'string' || payload.length > 2100000 || this.closed) return;
        // Return from the synchronous ArkWeb proxy before calling back into the web controller.
        Promise.resolve().then(() => this.dispatch(payload)).catch(() => {});
    }

    private async dispatch(payload: string): Promise<void> {
        if (!this.trusted()) return;
        const request = JSON.parse(payload) as Request;
        if (typeof request.id !== 'string' || !/^[0-9a-f]{32}$/.test(request.id)) return;
        try {
            const value = await this.handle(request);
            this.reply({ id: request.id, ok: true, value: value });
        } catch (_) {
            const storage = request.op === 'writeBook' || request.op === 'readBook';
            this.reply({ id: request.id, ok: false, reason: storage ? 'storage' : 'unavailable' });
        }
    }

    foreground(active: boolean): void {
        this.active = active;
        if (active) return;
        if (!this.choosing || this.closed) this.clearDocument();
        this.reply({ topic: 'background', value: null });
        this.connections.forEach((link: Transport) => link.close());
    }

    destroy(): void {
        this.closed = true;
        this.foreground(false);
        this.store.close();
    }
}
