import { x25519 } from '@noble/curves/ed25519';
import { sha256 } from '@noble/hashes/sha2';
import { hkdf } from '@noble/hashes/hkdf';
import { hmac } from '@noble/hashes/hmac';
import { gcm } from '@noble/ciphers/aes';

export type Access = 'view' | 'control';
export type Route = { kind: 'lan' | 'mesh'; address: string };
export type Invite = { key: string; route: Route; secret: string; expires: number };
export type Turn = { server: string; user: string; password: string; relayOnly: boolean };
export type AccountPair = { host: Turn; viewer: Turn };
export type Fields = Record<string, unknown>;
export type Packet = Record<string, Fields>;
export type Pointer = 'move' | 'leftDown' | 'leftUp' | 'rightDown' | 'rightUp' | 'drag';
export type Input =
    | { pointer: { _0: Pointer; _1: number; _2: number } }
    | { scroll: { _0: number } }
    | { key: { _0: number; _1: boolean; _2: number } }
    | { text: { _0: string } };

export const errors = {
    backup: '无法读取恢复文件，请检查文件和备份口令。只可恢复到未使用过的新设备簿。',
    profile: '请检查设备名称、分组和可选的网卡地址。',
    deviceID: '请确认设备 ID 和协调服务域名。若有多个匹配，请使用完整配对码。',
    invalid: '配对码无效，请粘贴共享端生成的完整配对码，并确认两端版本一致。',
    expired: '配对码已过期，请在共享端重新生成。',
    unauthorized: '设备未获授权。请检查共享端的设备授权或重新配对。',
    timeout: '等待超时，请检查对端是否在线并重试。',
    unavailable: '连接失败，请检查共享端、接入地址和网络。',
    gateway: '此网页未配置该接入地址。请使用匹配的网关，或使用客户端直连。',
    network: '网络发生变化，远程连接已中断。',
    closed: '连接已中断，可以从已配对设备重新连接。',
    declined: '对方拒绝了本次连接。',
    storage: '设备身份无法读取或保存。已保留原数据并停止接入，请检查本机存储。',
    media: '远程画面不可用，请检查显示器、共享权限和网络。',
    unsupported: '当前环境不支持安全连接或 WebRTC，请更新系统或更换客户端。',
    locked: '远程 Mac 已锁屏，请从单独获锁屏授权的设备选择「控制」。',
    screenSharing: '被控 Mac 的屏幕共享服务不可用，请检查系统共享设置。',
    signIn: 'Mac 系统登录已结束。请核对账户和屏幕共享权限后重试。',
    permission: '当前桌面无法共享或控制，请检查已登录用户、系统权限和显示器。',
    scan: '无法读取二维码。请检查相机权限、从图片识别，或粘贴配对码。',
    busy: '当前设备正在使用中，请结束现有连接后再试。',
    self: '请使用另一台设备的 ID 或配对码。'
};
export type Reason = keyof typeof errors;
export class Fault extends Error {
    constructor(readonly reason: Reason) { super(reason); }
}
export function reason(error: unknown, fallback: Reason = 'unavailable'): Reason {
    return error instanceof Fault ? error.reason : fallback;
}
/** DOM buffer arguments accept ordinary ArrayBuffers. Borrow the exact view when safe. */
export function bufferView(bytes:Uint8Array):Uint8Array<ArrayBuffer> {
    return bytes.buffer instanceof ArrayBuffer ?
        new Uint8Array(bytes.buffer,bytes.byteOffset,bytes.byteLength) : Uint8Array.from(bytes);
}
export function ensure(ok: unknown, fault: Reason = 'invalid'): asserts ok {
    if (!ok) throw new Fault(fault);
}
export const encoder = new TextEncoder();
export const utf8 = (s: string) => encoder.encode(s);
export function json(data: Uint8Array): unknown {
    try { return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(data)); }
    catch { throw new Fault('invalid'); }
}
export function fields(value: unknown): Fields {
    ensure(value && typeof value === 'object' && !Array.isArray(value));
    return value as Fields;
}
export function one(value: unknown): [string, Fields] {
    const entries = Object.entries(fields(value));
    ensure(entries.length === 1);
    return [entries[0][0], fields(entries[0][1])];
}
export function message(name: string, ...args: unknown[]): Packet {
    const payload: Fields = {};
    args.forEach((value, index) => { if (value != null) payload['_' + index] = value; });
    return { [name]: payload };
}
export function concat(...parts: Uint8Array[]): Uint8Array<ArrayBuffer> {
    const output = new Uint8Array(parts.reduce((size, p) => size + p.length, 0));
    let offset = 0;
    for (const part of parts) { output.set(part, offset); offset += part.length; }
    return output;
}
export function b64(data: Uint8Array): string {
    let encoded = '';
    for (let index = 0; index < data.length; index += 8192) {
        encoded += String.fromCharCode(...data.subarray(index, index + 8192));
    }
    return btoa(encoded);
}
export function from64(value: unknown, length?: number): Uint8Array<ArrayBuffer> {
    ensure(typeof value === 'string' && value.length > 0 && value.length <= 4 * 1024 * 1024);
    try {
        const bytes = Uint8Array.from(atob(value), c => c.charCodeAt(0));
        ensure((length === undefined || length === bytes.length) && b64(bytes) === value);
        return bytes;
    } catch { throw new Fault('invalid'); }
}
export const random = (size = 32) => crypto.getRandomValues(new Uint8Array(size));
export const hex = (data: Uint8Array) => Array.from(data, c => c.toString(16).padStart(2, '0')).join('');
export function fingerprint(key: string): string { return hex(sha256(from64(key, 32))); }
export const shortID = (key: string) => fingerprint(key).slice(0,10).toUpperCase();
/** A display ID selects a temporary invitation. Only the full key authenticates a peer. */
export function normalizeDeviceID(value: string): string|undefined {
    if (value.length > 64 || /[^0-9a-fA-F \t\r\n-]/.test(value)) return;
    const id = value.replace(/[ \t\r\n-]/g,'').toUpperCase();
    return id.length === 10 ? id : undefined;
}

declare const __FOLDREACH_COORDINATOR__: string;
export const defaultCoordinator = typeof __FOLDREACH_COORDINATOR__ === 'string' ? __FOLDREACH_COORDINATOR__ : '';
export const now = () => Math.floor(Date.now() / 1000);

/** Remove whitespace added while copying a QR payload between apps. */
export function normalizeInvite(value: string): string {
    return value.replace(/[\s\u200b-\u200d\u2060\ufeff]/g, '');
}

export function validateRoute(route: Route): Route {
    const { kind, address } = fields(route);
    ensure(typeof address === 'string' && address.length <= 253);
    const labels = address.split('.');
    if (kind === 'lan') {
        const [a, b] = labels.map(Number);
        ensure(labels.length === 4 && labels.every(x => /^(0|[1-9][0-9]{0,2})$/.test(x) && Number(x) <= 255));
        ensure(a === 10 || a === 172 && b >= 16 && b <= 31 || a === 192 && b === 168 ||
               a === 100 && b >= 64 && b <= 127);
    } else {
        ensure(kind === 'mesh' && labels.length >= 2 && /^[a-z]/i.test(labels.at(-1)!) &&
            labels.every(x => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(x)));
    }
    return { kind, address };
}

export function encodeInvite(invite: Invite): string {
    const { kind, address } = validateRoute(invite.route);
    const raw = { host:invite.key, secret:invite.secret, expires:invite.expires, route:message(kind, address) };
    return 'foldreach:1:' + b64(utf8(JSON.stringify(raw)));
}

export function parseInvite(input: string, time = now()): Invite {
    ensure(typeof input === 'string');
    const value = normalizeInvite(input);
    ensure(value.length <= 1536 && value.startsWith('foldreach:1:'));
    const raw = fields(json(from64(value.slice(12))));
    const [kind, data] = one(raw.route);
    ensure((kind === 'mesh' || kind === 'lan') && typeof data._0 === 'string');
    const route = validateRoute({kind, address:data._0});
    const key = b64(from64(raw.host, 32));
    const secret = b64(from64(raw.secret, 32));
    ensure(typeof raw.expires === 'number' && Number.isSafeInteger(raw.expires) && raw.expires <= time + 360);
    ensure(raw.expires > time, 'expired');
    return { key, secret, expires:raw.expires, route };
}

export function access(value: unknown): Access {
    ensure(value === 'control' || value === 'view');
    return value;
}
export function limit(request: Access, grant: Access): Access {
    return request === 'control' && grant === 'control' ? 'control' : 'view';
}

export function turn(value: unknown): Turn {
    const { server, user, password, relayOnly } = fields(value);
    ensure(typeof server === 'string' && typeof relayOnly === 'boolean' &&
        typeof user === 'string' && typeof password === 'string' &&
        [user, password].every(s => s.length > 0 && utf8(s).length <= 128));
    validateRoute({kind:'mesh',address:server});
    return {server, user, password, relayOnly};
}

export function validInput(raw: unknown): raw is Input {
    try {
        const [kind, data] = one(raw);
        const { _0: a, _1: b, _2: c } = data;
        switch (kind) {
        case 'key':
            return typeof a === 'number' && Number.isInteger(a) && a >= 0 && a < 128 && typeof b === 'boolean' &&
                typeof c === 'number' && Number.isInteger(c) && c >= 0 && c <= 0x1e0000 && (c & ~0x1e0000) === 0;
        case 'pointer':
            return typeof a === 'string' && ['move','drag','leftDown','leftUp','rightDown','rightUp'].includes(a)
                && [b, c].every(x => typeof x === 'number' && x >= 0 && x <= 1);
        case 'text': return typeof a === 'string' && a.length > 0 && a.length <= 64;
        case 'scroll': return typeof a === 'number' && Number.isInteger(a) && Math.abs(a) <= 1000;
        default: return false;
        }
    } catch { return false; }
}

/** The private seed belongs only to the local book. A registration proof is scoped to one peer. */
export class Identity {
    readonly publicKey: Uint8Array;
    readonly key: string;
    constructor(private readonly seed = random()) {
        ensure(seed.length === 32);
        this.publicKey = x25519.getPublicKey(seed);
        this.key = b64(this.publicKey);
    }
    privateSeed(): string { return b64(this.seed); }
    shared(peer: Uint8Array): Uint8Array {
        ensure(peer.length === 32 && b64(peer) !== this.key);
        try { return x25519.getSharedSecret(this.seed, peer); }
        catch { throw new Fault('unauthorized'); }
    }
    pair(key: string, host: boolean): string {
        const peer = from64(key, 32);
        const info = host ? concat(this.publicKey, peer) : concat(peer, this.publicKey);
        return hex(hkdf(sha256, this.shared(peer), utf8('foldreach/online/v2'), info, 32));
    }
    proof(key: string, token: string): string {
        ensure(/^[\x20-\x7e]{32,128}$/.test(token));
        return hex(hmac(sha256, utf8(token), utf8('foldreach/online/v2/' + this.pair(key,true))));
    }
}

function sequence(index: number): Uint8Array {
    const bytes = new Uint8Array(8);
    new DataView(bytes.buffer).setBigUint64(0, BigInt(index));
    return bytes;
}

/** One directional key and sequence per sender. Any failure ends this connection. */
export class Cipher {
    readonly code: string;
    private readonly tx: Uint8Array;
    private readonly rx: Uint8Array;
    private sent = 0;
    private received = 0;

    constructor(local: Identity, remote: string, ephemeral: Identity, other: Uint8Array, host: boolean) {
        const peer = from64(remote,32);
        const transcript = host ? concat(local.publicKey,peer,ephemeral.publicKey,other)
            : concat(peer,local.publicKey,other,ephemeral.publicKey);
        const salt = sha256(concat(utf8('foldreach/v1'),transcript));
        const shared = concat(local.shared(peer),ephemeral.shared(other));
        const derive = (label:string) => hkdf(sha256,shared,salt,utf8(label),32);
        this.tx = derive(host ? 'host' : 'viewer');
        this.rx = derive(host ? 'viewer' : 'host');
        this.code = hex(derive('verify').slice(0,4)).toUpperCase();
        shared.fill(0);
    }
    seal(data: Packet): Uint8Array {
        const nonce = random(12);
        return concat(nonce, gcm(this.tx,nonce,sequence(this.sent++)).encrypt(utf8(JSON.stringify(data))));
    }
    open(packet: Uint8Array): Packet {
        ensure(packet.length > 28 && packet.length <= 262144);
        try {
            const clear = gcm(this.rx,packet.slice(0,12),sequence(this.received++)).decrypt(packet.slice(12));
            const value = json(clear);
            one(value);
            return value as Packet;
        } catch { throw new Fault('unauthorized'); }
    }
}
