import { Fault, Reason, errors, fields, from64, hex, json, random } from '../core/protocol';

export type Platform = 'browser' | 'windows' | 'linux' | 'macos' | 'android' | 'harmonyos';
export interface DeviceInfo {
    platform: Platform;
    addresses: string[];
    host: boolean;
    unlocked: boolean;
    canControl: boolean;
    camera: boolean;
    autostart?: boolean;
    updates?: boolean;
    auxiliary?: boolean;
    portal?: boolean;
    adapters?:Record<string,string>;
    protocols?:Record<string,string>;
    discovery?: boolean;
    wake?: boolean;
    windows?: boolean;
}

interface Bridge {
    postMessage(payload: string): void;
    subscribe?(handler: (value: string) => void): void;
}

declare global {
    interface Window {
        FoldreachNative?: Bridge;
        foldreachReceive?: (encoded: string) => void;
    }
}

const pending = new Map<string, { resolve: (value: unknown) => void; reject: (failure: Fault) => void }>();
const handlers = new Map<string, Set<(value: unknown) => void>>();
export const ticket = () => hex(random(16));
export const isNative = () => !!window.FoldreachNative;

export function onNative(topic: string, action: (data: unknown) => void): () => void {
    const set = handlers.get(topic) ?? new Set();
    set.add(action);
    handlers.set(topic,set);
    return () => { set.delete(action); if (!set.size) handlers.delete(topic); };
}

export function installBridge(): void {
    // Native replies are base64 data. They are never interpolated as executable JS.
    window.foldreachReceive = (encoded: string) => {
        const packet = fields(json(from64(encoded)));
        if (typeof packet.topic === 'string') {
            handlers.get(packet.topic)?.forEach(action => action(packet.value));
        } else if (typeof packet.id === 'string') {
            const callback = pending.get(packet.id);
            if (!callback) return;
            if (packet.ok === true) callback.resolve(packet.value);
            else {
                const name = packet.reason;
                const known = typeof name === 'string' && Object.hasOwn(errors,name);
                callback.reject(new Fault(known ? name as Reason : 'unavailable'));
            }
        }
    };
    window.FoldreachNative?.subscribe?.(window.foldreachReceive);
}

export async function invoke<T>(op: string, args: object = {}, timeout = 12000): Promise<T> {
    const bridge = window.FoldreachNative;
    if (!bridge) throw new Fault('unsupported');
    const id = ticket();
    return new Promise<T>((resolve,reject) => {
        const timer = setTimeout(() => {
            pending.delete(id);
            reject(new Fault('timeout'));
        },timeout);
        const finish = () => { pending.delete(id); clearTimeout(timer); };
        pending.set(id, {
            resolve: value => { finish(); resolve(value as T); },
            reject: error => { finish(); reject(error); }
        });
        try { bridge.postMessage(JSON.stringify({id,op,...args})); }
        catch { finish(); reject(new Fault('closed')); }
    });
}

export async function getInfo(): Promise<DeviceInfo> {
    if (isNative()) return invoke<DeviceInfo>('info');
    return {platform:'browser', addresses:[], host:false, unlocked:true, canControl:false, camera:!!navigator.mediaDevices};
}
