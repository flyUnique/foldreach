import { ensure, fields, validateRoute } from './protocol';

export type NativeProtocol = 'rdp' | 'vnc' | 'screenSharing';

export interface NativeEndpoint {
    protocol: NativeProtocol;
    host: string;
    port: number;
}
export interface NativeHost extends NativeEndpoint {
    at: number;
}

/** Restrict stored and launched endpoints to the same private IPv4 routes as the desktop shell. */
export function nativeEndpoint(value: unknown): NativeEndpoint {
    const {protocol,host,port} = fields(value);
    ensure(typeof host === 'string' && typeof port === 'number' && validNativePort(port));
    validateRoute({kind:'lan',address:host});
    return {protocol:nativeProtocol(protocol),host,port};
}

export function endpointID({protocol,host,port}: NativeEndpoint): string {
    return protocol + ':' + host + ':' + port;
}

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
