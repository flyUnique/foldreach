import { Fault, Reason, Route, b64, ensure, from64, validateRoute } from '../core/protocol';
import { invoke, isNative, onNative, ticket } from './bridge';

type Consumer = { accept: (bytes: Uint8Array) => void; reject: (error: Fault) => void };

/** One outstanding read, bounded buffering and a single cancellation boundary per connection. */
export class Wire {
    private waiting?: Consumer;
    private queue: Uint8Array[] = [];
    private buffered = 0;
    private error?: Fault;
    private timer?: ReturnType<typeof setTimeout>;
    private detach?: () => void;

    constructor(private write: (data: Uint8Array) => Promise<void>, private tearDown: () => void) {}

    bind(signal: AbortSignal): void {
        this.detach?.();
        const abort = () => this.close();
        this.detach = () => signal.removeEventListener('abort',abort);
        if (signal.aborted) abort();
        else signal.addEventListener('abort',abort,{once:true});
    }
    expire(ms: number): void {
        clearTimeout(this.timer);
        if (!this.error && ms > 0) this.timer = setTimeout(() => this.close('timeout'),ms);
    }
    push(data: Uint8Array): void {
        if (this.error) return;
        if (!data.length || data.length > 262144 || this.buffered + data.length > 524288 || this.queue.length >= 8) {
            this.close('invalid');
            return;
        }
        if (this.waiting) {
            const waiter = this.waiting;
            this.waiting = undefined;
            waiter.accept(data);
        } else {
            this.queue.push(data);
            this.buffered += data.length;
        }
    }
    async receive(): Promise<Uint8Array> {
        ensure(!this.waiting);
        const data = this.queue.shift();
        if (data) { this.buffered -= data.length; return data; }
        if (this.error) throw this.error;
        return new Promise((accept,reject) => { this.waiting = {accept,reject}; });
    }
    async send(data: Uint8Array): Promise<void> {
        if (this.error) throw this.error;
        ensure(data.length > 0 && data.length <= 262144);
        await this.write(data);
    }
    close(cause: Reason = 'closed', drain = false): void {
        if (this.error) return;
        this.error = new Fault(cause);
        clearTimeout(this.timer);
        this.detach?.();
        if (!drain) this.queue = [];
        this.waiting?.reject(this.error);
        this.waiting = undefined;
        this.tearDown();
    }
}

function nativeWire(socket: string, signal: AbortSignal): Wire {
    const unsubscribe = onNative('wire:' + socket, value => {
        if (value == null) wire.close('closed',true);
        else {
            try { wire.push(from64(value)); }
            catch { wire.close('invalid'); }
        }
    });
    const wire = new Wire(data => invoke('write',{socket, data:b64(data)}), () => {
        unsubscribe();
        void invoke('close',{socket}).catch(() => {});
    });
    wire.bind(signal);
    return wire;
}

/** Native shells provide bounded frames. Browsers can only contact their own configured gateway. */
export async function dial(route: Route, signal: AbortSignal): Promise<Wire> {
    validateRoute(route);
    ensure(!signal.aborted,'closed');
    if (isNative()) {
        const socket = ticket();
        const wire = nativeWire(socket,signal);
        try {
            await invoke('open',{socket,route});
            ensure(!signal.aborted,'closed');
            return wire;
        } catch (error) { wire.close(); throw error; }
    }
    const endpoint = new URL('/signal/' + route.kind + '/' + route.address,location.href);
    endpoint.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(endpoint.href);
    ws.binaryType = 'arraybuffer';
    const wire = new Wire(async data => {
        ensure(ws.readyState === WebSocket.OPEN && ws.bufferedAmount <= 524288,'closed');
        ws.send(data);
    },() => ws.close());
    wire.bind(signal);
    try {
        await new Promise<void>((resolve,reject) => {
            wire.expire(12000);
            ws.onopen = () => { wire.expire(0); resolve(); };
            ws.onmessage = event => {
                if (!(event.data instanceof ArrayBuffer)) wire.close('invalid');
                else wire.push(new Uint8Array(event.data));
            };
            ws.onclose = () => { wire.close('closed',true); reject(new Fault('gateway')); };
            ws.onerror = () => { wire.close('unavailable'); reject(new Fault('gateway')); };
        });
        return wire;
    } catch (error) { wire.close(); throw error; }
}

/** An accepted socket is paused until its per-connection receiver has been installed. */
export async function listen(address: string, signal: AbortSignal, accept: (wire: Wire) => void,
                             failed: () => void,service?:string): Promise<void> {
    validateRoute({kind:'lan',address});
    ensure(!signal.aborted,'closed');
    const listener = ticket();
    const unsubscribe = onNative('listen:' + listener, socket => {
        if (signal.aborted) return;
        if (typeof socket !== 'string') { failed(); return; }
        const wire = nativeWire(socket,signal);
        void invoke('accept',{socket}).then(() => {
            if (!signal.aborted) accept(wire);
            else wire.close();
        },() => wire.close());
    });
    const stop = () => {
        unsubscribe();
        void invoke('unlisten',{listener}).catch(() => {});
    };
    signal.addEventListener('abort',stop,{once:true});
    try { await invoke('listen',{listener,address,service}); }
    catch (error) { stop(); throw error; }
}
