import { DeviceBook } from '../core/book';
import { Endpoint, endpoints } from '../core/policy';
import { Access, AccountPair, Invite, Reason, ensure, fingerprint, reason } from '../core/protocol';
import { DeviceInfo } from '../platform/bridge';
import { Wire, listen } from '../platform/wire';
import { Channel, authenticate, register } from './signaling';
import type { HostPolicy } from './session';

export interface Invitation { invite: Invite; token?: string; knownOnly: boolean; allowDeviceID?: boolean }
interface Owner {
    book: DeviceBook;
    info: DeviceInfo;
    changed(): void;
    accept(source: Standby, link: Channel, policy: HostPolicy): void;
    failed(source: Standby, error: Reason): void;
}

/** A generation of standby listeners. Only an authenticated connection can take ownership of its socket. */
export class Standby {
    private controller = new AbortController();
    private ready = new Set<Endpoint>();
    private all: Endpoint[] = [];
    private opening = 0;
    private expiry?: ReturnType<typeof setTimeout>;
    constructor(private owner: Owner, readonly offer?: Invitation) {}
    get active(): number { return this.ready.size; }
    get total(): number { return this.all.length; }
    get signal(): AbortSignal { return this.controller.signal; }

    start(): void {
        const {book,info} = this.owner;
        if (this.offer) {
            const {invite} = this.offer;
            this.expiry = setTimeout(() => this.owner.failed(this,'expired'),Math.max(0,invite.expires*1000-Date.now()));
            this.all = [{route:invite.route,grants:new Map(),allowed:new Map()}];
        } else if (!info.portal && !book.paused) this.all = endpoints(book.peers,info.addresses,info.canControl,info.adapters);
        this.all.forEach(group => { void this.loop(group); });
    }
    stop(): void {
        this.controller.abort();
        clearTimeout(this.expiry);
        this.ready.clear();
    }
    private listening(group: Endpoint): void {
        if (!this.signal.aborted) { this.ready.add(group); this.owner.changed(); }
    }
    private async open(wire: Wire, group: Endpoint, accounts?: AccountPair, cap?: Access): Promise<void> {
        if (this.signal.aborted || this.opening >= 5) { wire.close(); return; }
        this.opening++;
        try {
            const book = this.owner.book;
            const link = await authenticate(wire,book.identity,{
                known:new Set(book.peers.map(p => p.key)),grants:group.allowed,cap,
                invite:this.offer?.invite,knownOnly:this.offer?.knownOnly,allowDeviceID:this.offer?.allowDeviceID
            },accounts);
            if (this.signal.aborted) { wire.close(); return; }
            this.owner.accept(this,link,{control:this.owner.info.canControl,grant:group.grants.get(link.key),token:this.offer?.token,
                platform:this.owner.info.platform,endpoint:group.route});
        } catch { wire.close(); }
        finally { this.opening--; }
    }
    private async local(group: Endpoint): Promise<void> {
        const attempt = new AbortController();
        const cancel = () => attempt.abort();
        this.signal.addEventListener('abort',cancel,{once:true});
        try {
            let finish!: () => void;
            const done = new Promise<void>(resolve => { finish = resolve; });
            attempt.signal.addEventListener('abort',finish,{once:true});
            const advertise=!this.offer && [...group.grants.values()].some(grant=>grant.advertise);
            const service=advertise?'FR-'+fingerprint(this.owner.book.identity.key).slice(0,24):undefined;
            await listen(group.route.address,attempt.signal,wire => { void this.open(wire,group); },finish,service);
            this.listening(group);
            await done;
        } finally {
            this.signal.removeEventListener('abort',cancel);
            attempt.abort();
        }
    }
    private async remote(group: Endpoint): Promise<void> {
        const [pair] = group.grants;
        ensure(this.offer?.token || pair);
        const {wire,accounts,cap} = await register(this.owner.book.identity,group.route,this.signal,() => this.listening(group),
            this.offer ? {token:this.offer.token!,allowDeviceID:this.offer.allowDeviceID} : {peer:pair[0],grant:pair[1],platform:this.owner.info.platform});
        await this.open(wire,group,accounts,cap);
    }
    private async loop(group: Endpoint): Promise<void> {
        let backoff = 1000;
        while (!this.signal.aborted) {
            let failure: Reason = 'unavailable';
            try {
                if (group.route.kind === 'lan') await this.local(group);
                else await this.remote(group);
            } catch (error) { failure = reason(error); }
            if (this.signal.aborted) return;
            const wasReady = this.ready.delete(group);
            if (this.offer && !wasReady) { this.owner.failed(this,failure); return; }
            this.owner.changed();
            if (wasReady) backoff = 1000;
            await new Promise<void>(resolve => {
                const wake = () => { clearTimeout(timer); this.signal.removeEventListener('abort',wake); resolve(); };
                const timer = setTimeout(wake,backoff);
                this.signal.addEventListener('abort',wake,{once:true});
            });
            backoff = Math.min(30000,backoff*2);
        }
    }
}
