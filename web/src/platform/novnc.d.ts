declare module '@novnc/novnc' {
    export default class RFB extends EventTarget {
        constructor(target: HTMLElement, socket: unknown, options: { shared: boolean });
        scaleViewport: boolean;
        resizeSession: boolean;
        viewOnly: boolean;
        focusOnClick: boolean;
        background: string;
        sendCredentials(fields: { username: string; password: string }): void;
        sendKey(keysym: number, code: string, down?: boolean): void;
        disconnect(): void;
    }
}
declare module 'novnc-logging' {
    export function initLogging(level: 'none'): void;
}
