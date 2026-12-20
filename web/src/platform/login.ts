import RFB from '@novnc/novnc';
import { ARDHandshake, SegmentWindow, validCredential } from '../core/login';
import { ensure } from '../core/protocol';

export type LoginState = 'opening' | 'credentials' | 'authenticating' | 'display';

/** A raw noVNC transport bound to one approved Mac login session. No TCP endpoint, URL, or clipboard. */
export class LoginClient {
    readonly target = document.createElement('div');
    private readonly handshake = new ARDHandshake();
    private readonly queue: SegmentWindow;
    private readonly socket = {
        binaryType:'arraybuffer', protocol:'', readyState:1,
        onerror: () => {}, onopen: () => {}, onclose: (_event: {code:number}) => {},
        onmessage: (_event: {data:ArrayBuffer}) => {},
        send: (data: Uint8Array) => {
            if (this.closed) return;
            try { this.queue.write(data); } catch { this.fail(); }
        },
        close: () => { this.socket.readyState = 3; queueMicrotask(() => this.socket.onclose({code:1000})); }
    };
    private readonly client: RFB;
    private closed = false;
    private settling = false;
    private sent = false;
    private credentials?: {username:string;password:string};
    private timer?: ReturnType<typeof setTimeout>;
    state: LoginState = 'opening';

    constructor(send: (segment: Uint8Array) => void, private update: () => void, private failed: () => void) {
        this.queue = new SegmentWindow(send);
        this.target.className = 'mac-display';
        this.client = new RFB(this.target,this.socket,{ shared:true });
        this.client.scaleViewport = true;
        this.client.resizeSession = false;
        this.client.background = '#111827';
        this.client.viewOnly = true;
        this.client.addEventListener('credentialsrequired',event => {
            if (this.closed || this.settling) return;
            const types = (event as CustomEvent).detail?.types;
            if (this.sent || !Array.isArray(types) || types.join(',') !== 'username,password') {
                this.fail();
                return;
            }
            this.state = 'credentials';
            this.update();
        });
        this.client.addEventListener('connect',() => {
            if (this.closed || this.settling) return;
            if (!this.sent) { this.fail(); return; }
            this.clearCredentials();
            this.client.viewOnly = false;
            this.state = 'display';
            this.update();
        });
        for (const event of ['disconnect','securityfailure']) this.client.addEventListener(event,() => this.fail());
    }

    private clearCredentials(): void {
        if (this.credentials) {
            this.credentials.username = '';
            this.credentials.password = '';
            this.credentials = undefined;
        }
    }
    submit(username: string, password: string): void {
        ensure(!this.sent && !this.closed && !this.settling && this.state === 'credentials' &&
            validCredential(username) && validCredential(password),'signIn');
        this.state = 'authenticating';
        this.sent = true;
        this.credentials = {username,password};
        this.client.sendCredentials(this.credentials);
        this.update();
    }
    key(symbol: number, code = 'Unidentified'): void {
        if (!this.closed && !this.settling && this.state === 'display') this.client.sendKey(symbol,code);
    }
    receive(data: Uint8Array): void {
        if (this.settling) return;
        ensure(!this.closed && data.length > 0 && data.length <= 16384);
        for (const part of this.handshake.feed(data)) this.socket.onmessage({data:Uint8Array.from(part).buffer});
    }
    acknowledge(): void { if (!this.settling) this.queue.acknowledge(); }

    private fail(): void {
        if (this.closed || this.settling) return;
        this.settling = true;
        this.clearCredentials();
        this.client.viewOnly = true;
        // The Mac console can unlock just after the system stream closes.
        this.timer = setTimeout(() => { if (!this.closed) this.failed(); },2000);
    }
    close(): void {
        if (this.closed) return;
        this.closed = true;
        this.clearCredentials();
        clearTimeout(this.timer);
        this.queue.close();
        this.client.disconnect();
        this.target.replaceChildren();
        this.target.remove();
    }
}
