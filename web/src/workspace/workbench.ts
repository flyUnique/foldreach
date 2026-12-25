import { DeviceBook, Grant, Peer, SavedHost, Visit, sameRoute } from '../core/book';
import { Access, Invite, Reason, Route, b64, ensure, fingerprint, normalizeDeviceID, now, parseInvite, random, reason, shortID, validateRoute } from '../core/protocol';
import { DeviceInfo, getInfo, invoke, onNative } from '../platform/bridge';
import { Channel, presence } from './signaling';
import { Session } from './session';
import type { HostPolicy, Permissions } from './session';
import type { Recovery } from '../core/recovery';
import { nextAttempt } from './retry';
import { Invitation, Standby } from './standby';
import { NativeEndpoint, nativeEndpoint } from '../core/native-protocol';

export class Workbench {
    session?: Session;
    standby?: Standby;
    failure?: Reason;
    notice = '';
    changing = false;
    checking = false;
    readonly nearby=new Map<string,string>();
    readonly online = new Map<string,boolean>();
    private checkController?: AbortController;
    private rendering = false;
    private status = '';
    private lastRefresh = 0;
    private destroyed = false;
    private cleanups: Array<() => void> = [];

    constructor(readonly book: DeviceBook, public info: DeviceInfo, private readonly render: () => void) {}
    get mobileFiles():boolean {
        return this.info.platform==='android' || this.info.platform==='harmonyos' ||
            this.info.platform==='browser' && navigator.maxTouchPoints>0;
    }
    get invitation(): Invitation|undefined { return this.standby?.offer; }
    get granted(): number { return this.book.peers.filter(peer => peer.grant).length; }
    get busy(): boolean { return !!(this.session || this.invitation || this.changing); }

    start(): void {
        this.cleanups.push(onNative('background',() => this.suspend()),onNative('stop',() => this.stop()),
            onNative('refresh',() => { void this.refresh(); }),
            onNative('pause',() => { void this.pause(true); }));
        if(this.info.auxiliary) {
            const peer=this.book.peers[0];
            ensure(peer?.route && this.book.peers.length===1,'unauthorized');
            this.connect(peer,'view');
            return;
        }
        if (this.info.host) {
            this.cleanups.push(onNative('viewerConnected',value=>{
                const {key,route}=value as {key:string;route:Route};
                if (this.info.unlocked && sameRoute(this.book.find(key)?.route,route))
                    void this.book.remember(key,route,undefined,true).then(()=>this.changed(),()=>this.error('storage'));
            }));
            this.cleanups.push(onNative('visit',value=>{
                const {key,visit}=value as {key:string;visit:Visit};
                if(this.book.find(key) && visit.device===shortID(key) && !visit.hosting && visit.mode==='view')
                    void this.book.track(visit).then(()=>this.changed(),()=>this.error('storage'));
            }));
            const timer = setInterval(() => { void this.refresh(); },8000);
            this.cleanups.push(() => clearInterval(timer));
        }
        this.idle();
    }
    changed(): void {
        if (this.destroyed) return;
        if (this.info.host) {
            const sharing = this.session?.hosting === true;
            const mode = this.session?.mode;
            const status = {sharing,mode,standby:!this.info.portal && this.granted > 0 && !this.book.paused,connected:!!this.session,
                invitation:!!this.invitation,live:this.session?.phase==='live',
                stay:sharing && this.session?.phase==='live' && (this.session.automatic ||
                    this.session.persistent && this.book.find(this.session.key)?.grant?.access===this.session.mode)};
            if (this.status !== JSON.stringify(status)) {
                this.status = JSON.stringify(status);
                void invoke('status',status).catch(() => {});
            }
        }
        // Native acknowledgements and presence checks can complete during a Preact update.
        // Schedule one render after the current DOM transition has finished.
        if (this.rendering) return;
        this.rendering = true;
        queueMicrotask(() => {
            this.rendering = false;
            if (!this.destroyed) this.render();
        });
    }
    private async refresh(): Promise<void> {
        const sequence = ++this.lastRefresh;
        try {
            const info = await getInfo();
            if (this.destroyed || this.lastRefresh !== sequence || JSON.stringify(this.info) === JSON.stringify(info)) return;
            this.info = info;
            const route = this.session?.route ?? this.invitation?.invite.route;
            const invalid = route?.kind === 'lan' && !info.addresses.includes(route.address);
            const session = this.session;
            if (!info.unlocked || (session?.hosting && (invalid || (!info.canControl && session.mode === 'control')))) {
                session?.stop('permission');
            }
            if (this.invitation && (!info.unlocked || invalid)) { this.failure = 'permission'; this.clearStandby(); }
            if (!this.busy) this.idle();
            else this.changed();
        } catch {
            if (this.destroyed || this.lastRefresh !== sequence) return;
            this.info = {...this.info,unlocked:false,canControl:false};
            this.clearStandby();
            this.session?.stop('permission');
            this.error('permission');
        }
    }
    private clearStandby(): void { this.standby?.stop(); this.standby = undefined; }
    private idle(): void {
        if (this.destroyed || this.busy) return;
        this.clearStandby();
        if (this.info.host && !this.info.portal && this.info.unlocked && this.granted && !this.book.paused && this.failure !== 'storage') {
            this.standby = new Standby(this);
            this.standby.start();
        }
        this.changed();
    }
    private reset(): void {
        ensure(!this.busy && !this.destroyed,'busy');
        this.checkController?.abort();
        this.failure = undefined;
        this.notice = '';
        this.clearStandby();
    }
    clearNotice(): void { this.failure = undefined; this.notice = ''; this.changed(); }
    error(error: Reason): void { this.failure = error; this.notice = ''; this.changed(); }
    share(address: Route, knownOnly: boolean, token?: string, allowDeviceID=false): void {
        ensure(this.info.host && this.info.unlocked,'permission');
        const route = validateRoute(address);
        if (route.kind === 'lan') ensure(this.info.addresses.includes(route.address),'permission');
        else ensure(token && /^[\x20-\x7e]{32,128}$/.test(token));
        ensure(!knownOnly || this.book.peers.length > 0);
        ensure(!allowDeviceID || (route.kind === 'mesh' && !knownOnly));
        this.reset();
        const invite: Invite = {key:this.book.identity.key,route,secret:b64(random()),expires:now()+300};
        this.standby = new Standby(this,{invite,knownOnly,allowDeviceID,token:route.kind === 'mesh' ? token : undefined});
        this.changed();
        this.standby.start();
    }
    failed(source: Standby, error: Reason): void {
        if (source !== this.standby) return;
        this.clearStandby();
        this.failure = error;
        this.idle();
    }
    accept(source: Standby, link: Channel, policy: HostPolicy): void {
        const route = source.offer?.invite.route ?? policy.endpoint ?? policy.grant?.route;
        if (!route || (this.info.portal && (!source.offer || policy.grant || policy.control)) || this.standby !== source || this.session || this.changing || !this.info.unlocked) {
            link.wire.close();
            return;
        }
        this.standby = undefined;
        this.session = new Session(this,route,policy);
        // run() synchronously rebinds the authenticated socket to its new lifetime.
        void this.session.run(link);
        source.stop();
        this.changed();
    }
    connectID(value: string, server: string, mode: Access): void {
        const id = normalizeDeviceID(value);
        ensure(id && !this.info.auxiliary,'unauthorized');
        ensure(id !== shortID(this.book.identity.key),'self');
        const matches = this.book.peers.filter(peer => shortID(peer.key) === id);
        ensure(matches.length <= 1,'deviceID');
        const saved = matches[0];
        const address = server.trim().toLowerCase();
        if (saved?.route?.kind === 'mesh' && (!address || saved.route.address.toLowerCase() === address)) {
            this.connect(saved,mode);
            return;
        }
        const route = validateRoute({kind:'mesh',address});
        this.reset();
        this.session = new Session(this,route);
        void this.session.connectID(id,mode,saved?.key);
        this.changed();
    }
    pair(text: string, mode: Access): void {
        const {key,route,secret} = parseInvite(text);
        this.connect({key,route},mode,secret);
    }
    connect(peer: Peer, mode: Access, secret?: string, file?:File): void {
        ensure(peer.key !== this.book.identity.key,'self');
        ensure(!this.info.auxiliary || (!secret && mode==='view' && this.book.peers[0]?.key===peer.key),'unauthorized');
        ensure(peer.route && (secret || this.book.find(peer.key)?.route),'unauthorized');
        this.reset();
        this.session = new Session(this,peer.route);
        if(file && mode==='control' && !secret) this.session.stagedFile=file;
        void this.session.connect(peer,mode,secret);
        this.changed();
    }
    ended(current: Session, error?: Reason): void {
        if (current !== this.session) return;
        this.session = undefined;
        if(current.started) {
            const path=current.relayed===true ? 'relay' : current.route.kind==='lan' ? 'lan' :
                current.relayed===false ? 'direct':'unknown';
            const visit:Visit={
                device:shortID(current.key),at:current.started,
                seconds:Math.max(0,Math.round((Date.now()-current.started)/1000)),path,
                mode:current.mode,hosting:current.hosting,ended:error?'interrupted':'normal'
            };
            const stored=this.info.auxiliary?invoke('visit',{visit}):this.book.track(visit);
            void stored.then(()=>this.changed(),()=>{if(!this.destroyed) this.error('storage');});
        }
        const peer=this.book.find(current.key);
        const retry=nextAttempt(current,error);
        if(retry && !this.destroyed && !this.changing && this.info.unlocked && peer?.route &&
           peer.route.address===current.route.address && peer.route.kind===current.route.kind) {
            this.session=new Session(this,peer.route,undefined,retry);
            void this.session.connect(peer,current.mode);
            this.changed();
            return;
        }
        this.failure = error;
        this.notice = error ? '' : '连接已结束';
        this.idle();
    }
    stop(): void {
        if (this.session) this.session.stop();
        else if (this.invitation) { this.clearStandby(); this.idle(); }
    }
    private suspend(): void {
        this.checkController?.abort();
        if (this.info.host) {
            this.info = {...this.info,unlocked:false,canControl:false};
            this.clearStandby();
        }
        this.session?.stop();
        this.changed();
    }
    background(): void { if (!this.info.host) this.suspend(); }
    destroy(): void {
        this.destroyed = true;
        this.cleanups.forEach(fn => fn());
        this.clearStandby();
        this.checkController?.abort();
        this.session?.stop();
    }

    private async edit(change: () => Promise<void>, notice: string, affected?: string): Promise<void> {
        if (this.changing || this.destroyed) return;
        this.changing = true;
        this.clearStandby();
        this.checkController?.abort();
        if (this.session && (!affected || this.session.key === affected)) this.session.stop();
        this.clearNotice();
        try { await change(); this.notice = notice; }
        catch (error) { this.failure = reason(error,'storage'); }
        finally { this.changing = false; if (this.busy) this.changed(); else this.idle(); }
    }
    pause(value: boolean): Promise<void> {
        return this.edit(() => this.book.setPaused(value),value ? '已暂停无人值守' : '已恢复无人值守');
    }
    remove(key: string): Promise<void> {
        this.online.delete(key);
        return this.edit(() => this.book.remove(key),'已移除此设备的配对和授权',key);
    }
    revoke(key: string): Promise<void> {
        return this.edit(() => this.book.updateGrant(key),'已撤销这台设备的无人值守授权',key);
    }
    label(key:string,name:string,group:string,mac:string) {
        return this.edit(()=>this.book.label(key,name,group,mac),'设备资料已更新',key);
    }
    async wake(key:string) {
        ensure(this.info.wake && this.book.find(key)?.mac,'invalid');
        await invoke('wake',{key});
        this.failure=undefined;
        this.notice='已向本地网络发送唤醒请求。设备上线后即可连接。';
        this.changed();
    }
    async openViewer(key:string) {
        ensure(this.info.windows && this.book.find(key)?.route,'unauthorized');
        await invoke('openWindow',{key});
    }
    launching = false;
    async launchNative(target: NativeEndpoint): Promise<void> {
        const {protocol,host,port} = nativeEndpoint(target);
        ensure(this.info.protocols?.[protocol] && this.info.unlocked && !this.info.auxiliary,'unauthorized');
        ensure(!this.busy && !this.destroyed && !this.launching,'busy');
        this.launching = true;
        this.clearNotice();
        try {
            await invoke('launchProtocol',{protocol,route:{kind:'lan',address:host},port});
            if (this.destroyed || !this.info.unlocked) return;
            try {
                await this.book.rememberNativeHost({protocol,host,port});
                this.notice = '已打开系统客户端并保存主机。请在客户端中完成登录。';
            } catch {
                this.notice = '已打开系统客户端，但未能保存主机。请检查本机存储。';
            }
        } finally {
            this.launching = false;
            this.changed();
        }
    }
    async removeHost(host: SavedHost) {
        ensure(this.info.unlocked && !this.info.auxiliary && !this.destroyed,'unauthorized');
        await this.book.removeHost(host);
        this.clearNotice();
    }
    clearHistory() {
        return this.edit(()=>this.book.clearHistory(),'已清空本机连接记录');
    }
    restore(record:Recovery) {
        this.online.clear();
        return this.edit(()=>this.book.restore(record),'身份和已配对设备已恢复。接入仍暂停，请逐台检查授权。');
    }
    grant(key: string, mode: Access, route: Route, token?: string,options:Permissions={}): Promise<void> {
        ensure(this.info.host && !this.info.portal && this.info.unlocked && (mode === 'view' || this.info.canControl),'permission');
        const grant: Grant = {access:mode,route:validateRoute(route)};
        if(mode==='control' && options.display) grant.display=true;
        if(mode==='control' && options.audio) grant.audio=true;
        if (route.kind === 'mesh') {
            if(options.managed) grant.managed=true;
            const existing = this.book.find(key)?.grant;
            if (!token && existing?.proof && existing.route.address === route.address) grant.proof = existing.proof;
            else grant.proof = this.book.identity.proof(key,token ?? '');
        } else {
            ensure(this.info.addresses.includes(route.address),'permission');
            if(options.advertise) grant.advertise=true;
            if(options.binding) {
                ensure(this.info.adapters?.[route.address]===options.binding,'permission');
                grant.binding=options.binding;
            }
        }
        return this.edit(() => this.book.updateGrant(key,grant),'已保存这台设备的无人值守授权',key);
    }
    changeRoute(key: string, route: Route): Promise<void> {
        this.online.delete(key);
        return this.edit(() => this.book.updateRoute(key,validateRoute(route)),'已更新远程接入地址',key);
    }
    async checkOnline(): Promise<void> {
        if (this.checking || this.busy) return;
        this.checking = true;
        this.online.clear();
        this.nearby.clear();
        const controller = new AbortController();
        this.checkController = controller;
        this.changed();
        const targets = this.book.peers.filter(p => p.route?.kind === 'mesh');
        const check = async () => {
            while (targets.length && !controller.signal.aborted) {
                const peer = targets.shift()!;
                try {
                    const online = await presence(this.book.identity,peer,controller.signal);
                    if (!controller.signal.aborted) this.online.set(peer.key,online);
                } catch { /* unknown status, leave manual connect available */ }
                this.changed();
            }
        };
        const local=async()=>{
            if(!this.info.discovery || !this.book.peers.some(p=>p.route?.kind==='lan')) return;
            try {
                const hints=new Map(await invoke<[string,string][]>('discover'));
                if(controller.signal.aborted) return;
                for(const peer of this.book.peers) {
                    if(peer.route?.kind!=='lan') continue;
                    const address=hints.get('FR-'+fingerprint(peer.key).slice(0,24));
                    if(address) {
                        this.nearby.set(peer.key,validateRoute({kind:'lan',address}).address);
                        this.online.set(peer.key,true);
                    }
                }
            } catch { /* Discovery is optional. Manual addresses stay usable. */ }
        };
        await Promise.all([check(),check(),check(),local()]);
        this.checking = false;
        this.changed();
    }
}
