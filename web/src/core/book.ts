import { Access, Fault, Identity, Route, access, ensure, fields, from64, shortID, validateRoute } from './protocol';
import type { Recovery } from './recovery';
import { NativeEndpoint, NativeHost, endpointID, nativeEndpoint } from './native-protocol';

export interface Grant {
    access: Access;
    route: Route;
    proof?: string;
    managed?: boolean;
    advertise?:boolean;
    binding?:string;
    display?: boolean;
    audio?: boolean;
}
export interface Visit {
    device:string;
    at:number;
    seconds:number;
    hosting:boolean;
    mode:Access;
    path:'lan'|'relay'|'direct'|'unknown';
    ended:'normal'|'interrupted';
}

function validTime(at:unknown):at is number {
    return typeof at==='number' && Number.isSafeInteger(at) && at>0 && at<8640000000000;
}
function visit(row:unknown):Visit {
    const {device,at,seconds,hosting,mode,path,ended} = fields(row);
    ensure(typeof device==='string' && /^[A-F0-9]{10}$/.test(device) &&
        validTime(at) &&
        typeof seconds==='number' && Number.isSafeInteger(seconds) && seconds>=0 &&
        typeof hosting==='boolean' && (ended==='normal'||ended==='interrupted') &&
        (path==='lan'||path==='relay'||path==='direct'||path==='unknown'));
    return {device,at,seconds,hosting,mode:access(mode),path,ended};
}

function label(value:unknown, max:number): string|undefined {
    if (value===undefined) return;
    ensure(typeof value==='string' && value.length<=max && !/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/.test(value),'profile');
    return value.trim() || undefined;
}

export function normalizeMac(raw:unknown):string|undefined {
    if (raw === undefined || raw === '') return;
    ensure(typeof raw==='string' && /^(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}$/i.test(raw),'profile');
    const mac = raw.replace(/-/g,':').toUpperCase();
    ensure(!(parseInt(mac.slice(0,2),16) & 1) && mac !== '00:00:00:00:00:00','profile');
    return mac;
}

export interface Peer {
    name?:string;
    group?:string;
    mac?:string;
    key: string;
    route?: Route;
    grant?: Grant;
}
const hostLimit = 100;
interface ConnectedHost { key:string; at:number }
export type SavedHost = ConnectedHost | NativeHost;
export interface Book {
    version: 2;
    revision: number;
    seed: string;
    peers: Peer[];
    history: Visit[];
    connectedHosts: ConnectedHost[];
    nativeHosts: NativeHost[];
    paused: boolean;
}
export interface Store {
    read(): Promise<string | null>;
    write(serialized: string, previous: number): Promise<void>;
}
export function sameRoute(a?: Route, b?: Route): boolean {
    return !!a && !!b && a.address === b.address && a.kind === b.kind;
}
export function sameGrant(a?: Grant, b?: Grant): boolean {
    return !!a && !!b && sameRoute(a.route,b.route) && a.access === b.access && a.proof === b.proof &&
        !!a.managed === !!b.managed && !!a.advertise===!!b.advertise && a.binding===b.binding &&
         !!a.audio === !!b.audio && !!a.display === !!b.display;
}
function connected(book:Book, key:string, at:number) {
    const previous = book.connectedHosts.find(host=>host.key===key);
    if (previous && previous.at > at) return;
    book.connectedHosts = [{key,at},...book.connectedHosts.filter(host=>host.key!==key)]
        .sort((a,b)=>b.at-a.at).slice(0,hostLimit);
}

function decode(text: string): Book {
    ensure(text.length <= 1048576);
    const raw = fields(JSON.parse(text));
    ensure((raw.version === 1 || raw.version === 2) && typeof raw.revision === 'number' && Number.isSafeInteger(raw.revision) &&
        raw.revision > 0 && Array.isArray(raw.peers) && typeof raw.paused === 'boolean');
    const identity = new Identity(from64(raw.seed,32));
    const keys = new Set([identity.key]);
    const peers: Peer[] = raw.peers.map(record => {
        const {key,route,grant,name,group,mac} = fields(record);
        ensure(typeof key === 'string' && !keys.has(key));
        from64(key,32);
        keys.add(key);
        const peer: Peer = {key};
        if (raw.version === 2) {
            if (name!==undefined) peer.name=label(name,40);
            if (group!==undefined) peer.group=label(group,24);
            if (mac!==undefined) peer.mac=normalizeMac(mac);
        }
        if (route != null) peer.route = validateRoute(route as Route);
        if (grant != null) {
            const data = fields(grant);
            const inbound = validateRoute(data.route as Route);
            peer.grant = { access:access(data.access), route:inbound };
            for (const flag of ['audio','display'] as const) {
                if (data[flag] === undefined) continue;
                ensure(raw.version===2 && typeof data[flag]==='boolean' && peer.grant.access==='control');
                if (data[flag]) peer.grant[flag]=true;
            }
            if(data.advertise!==undefined || data.binding!==undefined) {
                ensure(raw.version===2 && inbound.kind==='lan');
                if(data.advertise!==undefined) {
                    ensure(typeof data.advertise==='boolean');
                    if(data.advertise) peer.grant.advertise=true;
                }
                if(data.binding!==undefined) {
                    ensure(typeof data.binding==='string' && /^[a-f0-9]{64}$/.test(data.binding));
                    peer.grant.binding=data.binding;
                }
            }
            if (data.managed !== undefined) {
                ensure(raw.version === 2 && typeof data.managed === 'boolean' && inbound.kind === 'mesh');
                if (data.managed) peer.grant.managed = true;
            }
            if (inbound.kind === 'mesh') {
                ensure(typeof data.proof === 'string' && /^[a-f0-9]{64}$/.test(data.proof));
                peer.grant.proof = data.proof;
            } else ensure(data.proof == null);
        }
        return peer;
    });
    const history = raw.version === 2 ? raw.history ?? [] : [];
    ensure(Array.isArray(history) && history.length<=80);
    const book:Book = {version:2, revision:raw.revision, seed:identity.privateSeed(),peers,
        history:history.map(visit),paused:raw.paused,connectedHosts:[],nativeHosts:[]};
    if (raw.version === 1) return book;
    if (raw.connectedHosts === undefined) {
        // Legacy visits only had a short fingerprint. Never guess between two matching peers.
        const byID = new Map<string,Peer|undefined>();
        for (const peer of peers) {
            const id = shortID(peer.key);
            byID.set(id,byID.has(id) ? undefined : peer);
        }
        for (const entry of book.history) {
            const peer = byID.get(entry.device);
            if (!entry.hosting && peer?.route) connected(book,peer.key,entry.at);
        }
    } else {
        ensure(Array.isArray(raw.connectedHosts) && raw.connectedHosts.length<=hostLimit);
        const eligible = new Set(peers.filter(peer=>peer.route).map(peer=>peer.key));
        book.connectedHosts = raw.connectedHosts.map(row=>{
            const {key,at} = fields(row);
            ensure(typeof key==='string' && eligible.delete(key) && validTime(at));
            return {key,at};
        });
    }
    if (raw.nativeHosts !== undefined) {
        ensure(Array.isArray(raw.nativeHosts) && raw.nativeHosts.length<=hostLimit);
        const seen = new Set<string>();
        book.nativeHosts = raw.nativeHosts.map(row=>{
            const endpoint = nativeEndpoint(row);
            const {at} = fields(row);
            const id = endpointID(endpoint);
            ensure(!seen.has(id) && validTime(at));
            seen.add(id);
            return {...endpoint,at};
        });
    }
    return book;
}

/** Serialized book mutations. A damaged or newer record is never replaced by a fresh identity. */
export class DeviceBook {
    private tail: Promise<void> = Promise.resolve();
    private current!: Book;
    private local!: Identity;
    private constructor(private store: Store) {}
    get identity(): Identity { return this.local; }
    get peers(): readonly Peer[] { return this.current.peers; }
    get history(): readonly Visit[] { return this.current.history; }
    get connectedHosts(): readonly ConnectedHost[] { return this.current.connectedHosts; }
    get nativeHosts(): readonly NativeHost[] { return this.current.nativeHosts; }
    get pristine(): boolean { return this.current.revision===1 && !this.peers.length && !this.history.length && !this.nativeHosts.length; }
    get paused(): boolean { return this.current.paused; }
    find(key: string): Peer | undefined { return this.peers.find(peer => peer.key === key); }

    static async load(store: Store): Promise<DeviceBook> {
        const book = new DeviceBook(store);
        try {
            const text = await store.read();
            if (text == null) {
                book.current = {version:2, revision:1, seed:new Identity().privateSeed(), peers:[], history:[],
                    nativeHosts:[],connectedHosts:[],paused:false};
                await store.write(JSON.stringify(book.current),0);
            } else book.current = decode(text);
            book.local = new Identity(from64(book.current.seed,32));
            return book;
        } catch { throw new Fault('storage'); }
    }

    private serialize(action: () => Promise<void>): Promise<void> {
        const next = this.tail.then(action);
        this.tail = next.catch(() => {});
        return next;
    }
    private async reload(): Promise<Book> {
        try {
            const raw = await this.store.read();
            ensure(raw != null);
            const next = decode(raw);
            ensure(next.seed === this.current.seed && next.revision >= this.current.revision);
            return next;
        } catch { throw new Fault('storage'); }
    }
    private edit(update: (book: Book) => void): Promise<void> {
        return this.serialize(async () => {
            const next = await this.reload();
            update(next);
            const previous = next.revision++;
            const serialized = JSON.stringify(next);
            try {
                const snapshot = decode(serialized);
                await this.store.write(serialized,previous);
                this.current = snapshot;
            } catch { throw new Fault('storage'); }
        });
    }
    /** Recheck the actual local policy before sharing and again before enabling input. */
    async authorize(key: string, expected: Grant): Promise<void> {
        return this.serialize(async () => {
            this.current = await this.reload();
            ensure(!this.paused && sameGrant(this.find(key)?.grant,expected),'unauthorized');
        });
    }

    /** A route denotes a successful outbound desktop. Resumes and auxiliary windows may only refresh a matching peer. */
    remember(key: string, route?: Route, grant?: Grant, existingOnly = false): Promise<void> {
        ensure(key !== this.identity.key, 'self');
        return this.edit(book => {
            const prior = book.peers.find(p => p.key === key);
            if (existingOnly) ensure(prior && sameRoute(prior.route,route) && !grant,'unauthorized');
            const entry = { ...prior, key };
            if (route) entry.route = validateRoute(route);
            if (grant) entry.grant = grant;
            book.peers = [entry, ...book.peers.filter(peer => peer.key !== key)];
            if (route) connected(book,key,Date.now());
        });
    }
    /** Only call after the system accepted the launch. No authentication state is inferred. */
    rememberNativeHost(target:NativeEndpoint):Promise<void> {
        return this.edit(book=>{
            const endpoint = nativeEndpoint(target);
            const id = endpointID(endpoint);
            book.nativeHosts = [{...endpoint,at:Date.now()},...book.nativeHosts.filter(h=>endpointID(h)!==id)]
                .slice(0,hostLimit);
        });
    }
    removeHost(host:SavedHost):Promise<void> {
        return this.edit(book=>{
            if ('key' in host) book.connectedHosts = book.connectedHosts.filter(h=>h.key!==host.key);
            else book.nativeHosts = book.nativeHosts.filter(h=>endpointID(h)!==endpointID(host));
        });
    }
    updateGrant(key: string, grant?: Grant): Promise<void> {
        return this.edit(book => {
            const peer = book.peers.find(p => p.key === key);
            ensure(peer, 'unauthorized');
            if (grant) peer.grant = grant;
            else delete peer.grant;
        });
    }
    updateRoute(key: string, route: Route): Promise<void> {
        return this.edit(book => {
            const peer = book.peers.find(p => p.key === key);
            ensure(peer, 'unauthorized');
            peer.route = validateRoute(route);
        });
    }
    label(key:string,name:string,group:string,mac:string):Promise<void> {
        return this.edit(book => {
            const peer = book.peers.find(p => p.key===key);
            ensure(peer,'unauthorized');
            peer.name = label(name,40);
            peer.group = label(group,24);
            peer.mac = normalizeMac(mac.trim());
        });
    }
    track(entry:Visit):Promise<void> {
        return this.edit(book => {
            if (!book.peers.some(peer => shortID(peer.key) === entry.device)) return;
            book.history = [visit(entry),...book.history].slice(0,80);
        });
    }
    clearHistory():Promise<void> { return this.edit(book => { book.history=[]; book.connectedHosts=[]; }); }
    remove(key: string): Promise<void> {
        return this.edit(book => {
            book.peers = book.peers.filter(peer => peer.key !== key);
            book.connectedHosts = book.connectedHosts.filter(host=>host.key!==key);
            book.history = book.history.filter(item=>item.device !== shortID(key));
        });
    }
    recovery():Recovery {
        return {format:'foldreach-recovery-1',seed:this.local.privateSeed(),
            peers:this.peers.map(({key,name,group,route})=>({key,name,group,route}))};
    }
    restore(recovery:Recovery):Promise<void> {
        return this.serialize(async () => {
            const prior=await this.reload();
            ensure(this.pristine && prior.revision===1 && !prior.peers.length && !prior.history.length && !prior.nativeHosts.length &&
                recovery.format==='foldreach-recovery-1' && Array.isArray(recovery.peers),'backup');
            for (const peer of recovery.peers) ensure(Object.keys(fields(peer))
                .every(k=>['key','name','group','route'].includes(k)),'backup');
            const next=decode(JSON.stringify({version:2,revision:2,seed:recovery.seed,
                peers:recovery.peers,history:[],paused:true}));
            await this.store.write(JSON.stringify(next),1);
            this.current=next;
            this.local=new Identity(from64(next.seed,32));
        });
    }
    setPaused(value: boolean): Promise<void> {
        return this.edit(book => { book.paused = value; });
    }
}
