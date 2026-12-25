import { Feature, allowedFeatures, selectFeatures } from '../core/features';
import type { AudioFormat } from '../core/audio';
import type { MediaStats } from '../core/quality';
import { recoverable, waitToRetry } from './retry';
import { LiveTools } from './live';
import { DeviceBook, Grant, Peer } from '../core/book';
import { Access, Fault, Fields, Input, Reason, Route, access, ensure, limit, message, reason, turn, validInput } from '../core/protocol';
import { Desktop, Dimensions, size } from '../platform/desktop';
import { invoke } from '../platform/bridge';
import { LoginClient } from '../platform/login';
import { Media } from '../platform/media';
import { Channel, join, joinByID, policyCheck } from './signaling';

type Phase = 'opening'|'verify'|'review'|'pending'|'negotiating'|'login'|'live'|'ended';
export type Permissions = Pick<Grant,'managed'|'display'|'audio'|'binding'|'advertise'>;
type Approval = { mode: Access; persist: boolean; permits: Permissions };
type Owner = { mobileFiles?:boolean; info?: {auxiliary?:boolean;portal?:boolean}; book: DeviceBook; changed(): void; ended(current: Session, error?: Reason): void };
export type HostPolicy = { grant?: Grant; token?: string; control: boolean; platform:string; endpoint?:Route };

let nextSession=0;

/** All timers, native resources and callbacks belong to this session. An ended instance is never reused. */
export class Session {
    readonly id = ++nextSession;
    readonly abort = new AbortController();
    phase: Phase = 'opening';
    mode: Access = 'view';
    key = '';
    deviceID?: string;
    code = '';
    requested: Access = 'view';
    automatic = false;
    login?: LoginClient;
    tools?: LiveTools;
    stagedFile?:File;
    get mobileFiles():boolean {return !!this.owner.mobileFiles;}
    stats: MediaStats = {};
    canRecover=false;
    private extras:Feature[]=[];
    private early:Fields[]=[];
    get offered():readonly Feature[] { return this.link?.features ?? []; }
    relayed?: boolean;
    screen?: MediaStream;
    dimensions?: Dimensions;
    started?: number;
    deadline?: number;
    private link?: Channel;
    private media?: Media;
    private desktop?: Desktop;
    private timer?: ReturnType<typeof setTimeout>;
    private verifyTimer?: ReturnType<typeof setTimeout>;
    private choice?: (approval?: Approval) => void;
    private save?: Grant;
    private needsLogin = false;
    private attaching = false;
    private proof?: string;

    constructor(private readonly owner: Owner, readonly route: Route, readonly policy?: HostPolicy, readonly retry=0) {
        this.expire(20000);
    }
    get persistent(): boolean { return !!this.save; }
    get hosting(): boolean { return !!this.policy; }
    private get alive(): boolean { return !this.abort.signal.aborted; }
    private check(): void { ensure(this.alive,'closed'); }
    private set(phase: Phase): void {
        this.check();
        this.phase = phase;
        this.owner.changed();
    }
    private expire(ms: number): void {
        clearTimeout(this.timer);
        this.deadline = ms ? Date.now()+ms : undefined;
        if (ms) this.timer = setTimeout(() => this.stop('timeout'),ms);
    }

    async connectID(id: string, mode: Access, pinned?: string): Promise<void> {
        this.deviceID = id;
        this.requested = mode;
        try {
            const link = await joinByID(this.owner.book.identity,this.route,id,mode,this.abort.signal,pinned);
            await this.run(link);
        } catch (error) { this.stop(reason(error)); }
    }

    async connect(peer: Peer, mode: Access, secret?: string): Promise<void> {
        this.key = peer.key;
        this.requested = mode;
        try {
            if(this.retry) {
                await waitToRetry(this.retry,this.abort.signal);
                this.check();
                ensure(this.owner.book.find(this.key)?.route,'unauthorized');
                this.expire(20000);
            }
            await this.run(await join(this.owner.book.identity,peer,mode,this.abort.signal,secret,undefined,this.retry>0));
        } catch (error) { this.stop(reason(error)); }
    }

    async run(link: Channel): Promise<void> {
        link.wire.bind(this.abort.signal);
        try {
            this.check();
            this.link = link;
            this.key = link.key;
            this.code = link.code;
            this.requested = link.requested;
            this.automatic = !!link.automatic;
            if (this.policy?.token) {
                this.proof = this.owner.book.identity.proof(link.key,this.policy.token);
                this.policy.token = undefined;
            }
            this.expire(this.automatic ? 12000 : 90000);
            this.set(this.automatic ? 'pending' : 'verify');
            if (this.policy) await this.host(link,this.policy);
            else await this.view(link);
        } catch (error) { this.stop(reason(error,'media')); }
        finally { link.wire.close(); this.link = undefined; }
    }

    private beforeDecision(link: Channel): Promise<[string,Fields]> {
        // One pending receive detects peer cancellation while the local approval UI is open.
        const next = link.receive().then(reply => {
            ensure(this.phase === 'pending' || this.phase === 'negotiating');
            return reply;
        });
        void next.catch(error => this.stop(reason(error,'closed')));
        return next;
    }
    private async decide(): Promise<Approval> {
        this.check();
        const approval = await new Promise<Approval|undefined>(resolve => { this.choice = resolve; });
        this.choice = undefined;
        ensure(approval,'closed');
        return approval;
    }
    confirm(mode: Access, persist = false, permits: Permissions={}): void {
        if (!this.choice || this.phase !== (this.hosting ? 'review' : 'verify')) return;
        if (this.owner.info?.portal) persist=false;
        if (this.hosting && !this.policy?.control) mode = 'view';
        this.set('pending');
        mode=limit(this.requested,mode);
        const options:Permissions={};
        if(this.hosting) {
            if(persist && this.route.kind==='lan') {
                if(permits.advertise) options.advertise=true;
                if(permits.binding) options.binding=permits.binding;
            }
            if(persist && permits.managed && this.route.kind==='mesh') options.managed=true;
            if(permits.display && mode==='control' && this.offered.includes('display')) options.display=true;
            if(permits.audio && mode==='control' && this.offered.includes('audioPCM')) options.audio=true;
        }
        this.choice({mode,persist:this.hosting && persist,permits:options});
    }
    decline(): void {
        if (!this.link || !['review','verify'].includes(this.phase)) { this.stop(); return; }
        this.set('pending');
        this.expire(1500);
        void this.link.send(message('decline')).catch(() => {}).finally(() => this.stop());
    }
    private negotiate(ice?: unknown): Media {
        ensure((this.route.kind === 'mesh') === (ice != null));
        this.expire(40000);
        this.set('negotiating');
        this.media = new Media(this.hosting,ice == null ? undefined : turn(ice),{
            opened: () => { void this.opened().catch(error => this.stop(reason(error,'media'))); },
            ended: error => this.stop(error),
            video: track => {
                if (this.alive) { this.screen = new MediaStream([track]); this.owner.changed(); }
            },
            input: value => {
                if (this.phase === 'live' && !this.tools?.switching && this.mode === 'control' && this.requested === 'control') {
                    this.media?.wakeCapture();
                    this.desktop?.apply(value);
                }
            },
            path: relayed => {
                if (this.alive && this.relayed !== relayed) { this.relayed = relayed; this.owner.changed(); }
            },
            stats: value => {
                if(this.phase==='live') {this.stats=value;this.owner.changed();}
            },
            extra: value => {
                if(this.phase==='negotiating' && this.extras.length && this.early.length<8) this.early.push(value);
                else {
                    ensure(this.phase==='live' && this.tools);
                    this.tools.receive(value);
                }
            },
            binary: value => {
                ensure(this.phase==='live' && this.tools);
                this.tools.binary(value);
            },
            login: (kind,fields) => this.handleLogin(kind,fields),
            segment: bytes => {
                if (this.attaching) return;
                ensure(this.phase === 'login' && this.login);
                this.login.receive(bytes);
                this.sendLogin('acknowledge');
            }
        },this.policy?.platform==='windows'?'sender':'capture');
        return this.media;
    }

    private async authorize(): Promise<void> {
        if (this.automatic && this.hosting) {
            ensure(this.policy?.grant,'unauthorized');
            const grant = this.policy.grant;
            await this.owner.book.authorize(this.key,grant);
            if (grant.managed) {
                await policyCheck(this.owner.book.identity,this.key,grant,this.mode,this.policy.platform,this.abort.signal);
                await this.owner.book.authorize(this.key,grant);
            }
        }
        this.check();
    }
    private async host(link: Channel, policy: HostPolicy): Promise<void> {
        ensure((await link.receive())[0] === 'confirm');
        this.check();
        if (!link.automatic) this.set('review');
        const answer = this.beforeDecision(link);
        let permit:Permissions=policy.grant??{};
        if (link.automatic) {
            this.mode = link.automatic;
            await this.authorize();
        } else {
            const {mode,persist,permits} = await this.decide();
            permit=permits;
            this.mode = mode;
            if (persist) this.save = {route:this.route,access:mode,proof:this.proof,...permit};
        }
        this.proof = undefined;
        this.check();
        ensure(this.mode === 'view' || policy.control,'permission');
        this.owner.changed();
        this.extras=allowedFeatures(link.features,this.mode,this.automatic,!!permit.display,!!permit.audio);
        this.desktop = new Desktop(() => this.stop('permission'),idle=>this.media?.screenIdle(idle));
        this.dimensions = await this.desktop.prepare(this.mode === 'control',0,
            this.extras.includes('display'),this.extras.includes('audioPCM'));
        this.check();
        const grant=message('grant',this.mode,link.accounts?.viewer);
        if(this.extras.length) grant.grant.extras=this.extras;
        await this.authorize();
        await link.send(grant);
        this.check();
        const media = this.negotiate(link.accounts?.host);
        await link.send(message('offer',await media.offer(),this.dimensions.width,this.dimensions.height));
        const [kind,body] = await answer;
        ensure(kind === 'answer');
        this.check();
        await media.finish(body._0);
    }
    private async view(link: Channel): Promise<void> {
        const reply = this.beforeDecision(link);
        if (!link.automatic) await this.decide();
        this.check();
        await link.send(message('confirm'));
        const [kind,data] = await reply;
        if (kind === 'locked') throw new Fault('locked');
        if (kind === 'systemLogin') {
            ensure(!this.retry && link.automatic === 'control' && this.requested === 'control','locked');
            this.stagedFile=undefined;
            this.needsLogin = true;
            this.mode = 'control';
        } else {
            ensure(kind === 'grant');
            this.mode = access(data._0);
            ensure((!link.automatic || link.automatic === this.mode) && limit(link.requested,this.mode) === this.mode);
            const allowed=allowedFeatures(link.features,this.mode,this.automatic,true,true);
            this.extras=selectFeatures(data.extras);
            ensure(this.extras.every(feature=>allowed.includes(feature)) &&
                (!this.retry || this.extras.includes('reconnect')),'unauthorized');
        }
        this.check();
        const media = this.negotiate(this.needsLogin ? data._0 : data._1);
        const [offer,body] = await link.receive();
        ensure(offer === 'offer');
        this.dimensions = size(body._1,body._2);
        this.check();
        await link.send(message('answer',await media.answer(body._0)));
    }

    private async opened(): Promise<void> {
        this.check();
        if (this.needsLogin) {
            ensure(!this.hosting && this.automatic && this.mode === 'control','locked');
            this.expire(180000);
            this.set('login');
        } else await this.beginDesktop();
    }
    private async beginDesktop(): Promise<void> {
        this.check();
        ensure(!this.needsLogin && this.media && this.phase === 'negotiating','locked');
        if (this.desktop) {
            await this.authorize();
            const track = await this.desktop.start(this.mode);
            await this.authorize();
            await this.media.publish(track);
        }
        this.check();
        ensure(this.dimensions);
        if (this.owner.info?.auxiliary) {
            await invoke('viewerConnected');
        } else if (!(this.hosting && this.automatic)) {
            await this.owner.book.remember(this.key,this.hosting ? undefined : this.route,this.save,this.automatic);
        }
        this.check();
        const media=this.media;
        if(!this.extras.includes('transfer')) this.stagedFile=undefined;
        this.tools=new LiveTools(this.hosting,this.extras,{
            send: frame=>media.send(message('extra',frame)),
            chunk: bytes=>media.binary(bytes),
            change: ()=>this.owner.changed(),
            fail: error=>this.stop(error),
            resize: dimensions=>{this.dimensions=dimensions;},
            quality: value=>media.select(value),
            switchDisplay: index=>this.switchDisplay(index),
            audio: (enable,opus)=>this.audio(enable,opus)
        });
        this.started = Date.now();
        this.expire(0);
        this.set('live');
        this.tools.start(this.dimensions,this.desktop?.count??1);
        for(const frame of this.early.splice(0)) this.tools.receive(frame);
        if (this.hosting && this.automatic) this.recheck();
    }
    private async audio(enabled:boolean,opus:boolean):Promise<AudioFormat> {
        const source=this.desktop;
        ensure(source && this.tools?.has('audioPCM') && this.phase==='live');
        if(enabled) await this.authorize();
        let active:AudioFormat;
        try {
            active=await source.audio(enabled,opus,bytes=>{
                if(this.phase!=='live' || source!==this.desktop || !this.tools?.audio || this.tools.switching) return;
                try {this.media?.binary(bytes);} catch {this.stop('closed');}
            },()=>{if(source===this.desktop) this.stop('media');});
        } catch { return false; }
        this.check();
        return active;
    }
    private async switchDisplay(index:number):Promise<Dimensions> {
        ensure(this.desktop && this.tools && this.tools.has('display') && this.phase==='live' && this.media);
        const count=this.desktop.count;
        await this.desktop.close();
        await this.authorize();
        this.desktop=new Desktop(() => this.stop('permission'),idle=>this.media?.screenIdle(idle));
        const dimensions=await this.desktop.prepare(true,index,true,this.tools.has('audioPCM'));
        this.check();
        ensure(this.desktop.count===count && index<count,'permission');
        const track=await this.desktop.start(this.mode);
        await this.authorize();
        await this.media.publish(track);
        this.check();
        if(this.tools.audio) ensure(await this.audio(true,this.tools.opus),'media');
        this.dimensions=dimensions;
        return dimensions;
    }
    private recheck(): void {
        this.verifyTimer = setTimeout(() => {
            void this.authorize().then(() => this.recheck(),error => this.stop(reason(error)));
        },8000);
    }
    private sendLogin(kind: string): void {
        this.check();
        this.media?.send(message('login',message(kind)));
    }
    private handleLogin(kind: string, data: Fields): void {
        ensure(this.phase === 'login' || this.attaching);
        switch (kind) {
        case 'unavailable': throw new Fault('screenSharing');
        case 'cancelled': throw new Fault('signIn');
        case 'ready':
            ensure(!this.attaching && !this.login);
            this.login = new LoginClient(bytes => this.media?.segment(bytes),() => this.owner.changed(),() => this.stop('signIn'));
            this.owner.changed();
            break;
        case 'acknowledge':
            if (!this.attaching) { ensure(this.login); this.login.acknowledge(); }
            break;
        case 'desktop':
            ensure(!this.attaching);
            this.dimensions = size(data._0,data._1);
            this.attaching = true;
            this.needsLogin = false;
            this.login?.close();
            this.login = undefined;
            this.expire(15000);
            this.set('negotiating');
            this.sendLogin('attached');
            break;
        case 'desktopReady':
            ensure(this.attaching);
            this.attaching = false;
            void this.beginDesktop().catch(error => this.stop(reason(error,'media')));
            break;
        default: throw new Fault('invalid');
        }
    }
    send(input: Input): void {
        if (this.hosting || this.tools?.switching || this.phase !== 'live' || this.mode !== 'control' || !validInput(input)) return;
        try { this.media?.send(message('input',input)); } catch { this.stop('closed'); }
    }
    stop(error?: Reason): void {
        if (!this.alive) return;
        this.canRecover=recoverable(this,this.extras.includes('reconnect'),error);
        this.phase = 'ended';
        this.tools?.close();
        this.stagedFile=undefined;
        this.early.length=0;
        this.abort.abort();
        this.choice?.();
        clearTimeout(this.timer);
        clearTimeout(this.verifyTimer);
        void this.desktop?.close();
        this.login?.close();
        this.media?.close();
        this.media=undefined;
        this.desktop=undefined;
        this.login=undefined;
        this.tools=undefined;
        this.choice=undefined;
        this.screen=undefined;
        this.owner.ended(this,error);
    }
}
