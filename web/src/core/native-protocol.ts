import { ensure } from './protocol';

export type NativeProtocol = 'rdp' | 'vnc' | 'screenSharing';

export const nativeProtocolLabels: Record<NativeProtocol,string> = {
    rdp: 'Windows RDP',
    vnc: 'VNC',
    screenSharing: 'Apple 屏幕共享'
};

export function nativePort(protocol: NativeProtocol): number {
    if (protocol === 'rdp') return 3389;
    return 5900;
}

export function validNativePort(value: number): boolean {
    return Number.isInteger(value) && value >= 1 && value <= 65535;
}

export function nativeProtocol(value: unknown): NativeProtocol {
    ensure(value === 'rdp' || value === 'vnc' || value === 'screenSharing');
    return value;
}
