import {
    Access, AccountPair, Cipher, Fault, Fields, Identity, Invite, Packet, Route, Turn, access,
    b64, concat, ensure, fields, fingerprint, json, limit, message, normalizeDeviceID, now, one, shortID, turn, utf8, validateRoute
} from '../core/protocol';
import { Grant, Peer, sameRoute } from '../core/book';
import { Feature, features, selectFeatures } from '../core/features';
import { Wire, dial } from '../platform/wire';

async function sendJSON(wire: Wire, data: object): Promise<void> {
    await wire.send(utf8(JSON.stringify({...data,protocol:'foldreach/1'})));
}
async function receiveJSON(wire: Wire): Promise<Fields> {
    const value = fields(json(await wire.receive()));
    ensure(value.protocol === undefined || value.protocol === 'foldreach/1', 'invalid');
    return value;
}

export interface OfferPolicy {
    invite?: Invite;
    knownOnly?: boolean;
    allowDeviceID?: boolean;
    cap?: Access;
    grants?: Map<string,Grant>;
    known: Set<string>;
}
export class Channel {
    readonly code: string;
    constructor(readonly wire: Wire, private cipher: Cipher, readonly key: string, readonly requested: Access,
                readonly automatic?: Access, readonly accounts?: AccountPair,
                readonly features:readonly Feature[] = [], readonly resumeOnly=false) {
        this.code = cipher.code;
    }
    async receive(): Promise<[string,Fields]> {
        const result = one(this.cipher.open(await this.wire.receive()));
        if (result[0] === 'decline') throw new Fault('declined');
        return result;
    }
    async send(packet: Packet): Promise<void> { await this.wire.send(this.cipher.seal(packet)); }
}

/** The public key only selects a grant. Its holder must still authenticate this fresh transcript. */
export async function authenticate(wire: Wire, identity: Identity, policy: OfferPolicy,
                                   accounts?: AccountPair): Promise<Channel> {
    wire.expire(8000);
    try {
        const hello = await wire.receive();
        ensure(hello.length === 64);
        const key = b64(hello.slice(0,32));
        const grant = policy.grants?.get(key);
        ensure(key !== identity.key && (policy.invite || grant),'unauthorized');
        const ephemeral = new Identity();
        const cipher = new Cipher(identity,key,ephemeral,hello.slice(32),true);
        await wire.send(ephemeral.publicKey);
        const [kind,request] = one(cipher.open(await wire.receive()));
        ensure(kind === 'request');
        const mode = access(request._1);
        const extras=selectFeatures(request.extras);
        ensure(request.resumeOnly==null || typeof request.resumeOnly==='boolean');
        const retry=request.resumeOnly===true;
        ensure(!retry || (!policy.invite && request.supportsLogin!==true && extras.includes('reconnect')),'unauthorized');
        let automatic: Access | undefined;
        if (policy.invite) {
            ensure(now() < policy.invite.expires,'expired');
            if (request._0 == null) {
                const byID = policy.allowDeviceID && !policy.knownOnly && policy.invite.route.kind === 'mesh';
                ensure(policy.known.has(key) || byID,'unauthorized');
            }
            else ensure(!policy.knownOnly && request._0 === policy.invite.secret, 'unauthorized');
        } else {
            ensure(grant && request._0 == null && request.supportsResume === true,'unauthorized');
            automatic = limit(limit(mode,grant.access),policy.cap ?? 'control');
        }
        const channel = new Channel(wire,cipher,key,mode,automatic,accounts,extras,retry);
        await channel.send(automatic ? message('resume',automatic) : message('verify'));
        wire.expire(0);
        return channel;
    } catch (error) { wire.close(); throw error; }
}

export async function request(wire: Wire, identity: Identity, peer: Peer, mode: Access,
                              secret?: string, resumeOnly=false, interactiveOnly=false): Promise<Channel> {
    wire.expire(10000);
    try {
        ensure(identity.key !== peer.key,'self');
        const ephemeral = new Identity();
        await wire.send(concat(identity.publicKey,ephemeral.publicKey));
        const cipher = new Cipher(identity,peer.key,ephemeral,await wire.receive(),false);
        const packet = message('request',secret,mode);
        ensure(!resumeOnly || (secret===undefined && !interactiveOnly),'unauthorized');
        packet.request.supportsResume = secret === undefined && !interactiveOnly;
        packet.request.extras=features;
        if (resumeOnly) packet.request.resumeOnly=true;
        else if (!interactiveOnly && !secret && mode === 'control') packet.request.supportsLogin = true;
        await wire.send(cipher.seal(packet));
        const [kind,response] = one(cipher.open(await wire.receive()));
        let automatic: Access | undefined;
        if (kind === 'resume') {
            automatic = access(response._0);
            ensure(!interactiveOnly && !secret && limit(mode,automatic) === automatic,'unauthorized');
        } else ensure(!resumeOnly && kind === 'verify','unauthorized');
        wire.expire(0);
        return new Channel(wire,cipher,peer.key,mode,automatic,undefined,features,resumeOnly);
    } catch (error) { wire.close(); throw error; }
}

function waitForRegistration(ms: number, signal: AbortSignal): Promise<void> {
    return new Promise((resolve,reject) => {
        const timer = setTimeout(() => { signal.removeEventListener('abort',stop); resolve(); },ms);
        const stop = () => { clearTimeout(timer); reject(new Fault('closed')); };
        if (signal.aborted) stop();
        else signal.addEventListener('abort',stop,{once:true});
    });
}

/** An idle listener may be registering again just after disconnect. Only retry before the
 * peer handshake, never after a request has reached the host or for an invitation. */
export async function join(identity: Identity, peer: Peer, mode: Access, signal: AbortSignal,
                           secret?: string, open = dial, resumeOnly=false): Promise<Channel> {
    ensure(peer.route && identity.key !== peer.key,'self');
    const delays = [350,950];
    for (let attempt=0; ; attempt++) {
        ensure(!signal.aborted,'closed');
        let wire: Wire | undefined;
        try {
            wire = await open(peer.route,signal);
            if (peer.route.kind === 'mesh') {
                wire.expire(12000);
                await sendJSON(wire,{role:'join',room:fingerprint(peer.key),pair:secret ? undefined : identity.pair(peer.key,false)});
                const reply = await receiveJSON(wire);
                ensure(reply.status === 'paired',reply.status === 'unavailable' ? 'unavailable' : 'invalid');
            }
        } catch (error) {
            wire?.close();
            if (secret !== undefined || !(error instanceof Fault) || error.reason !== 'unavailable' ||
                attempt >= delays.length) throw error;
            await waitForRegistration(delays[attempt],signal);
            continue;
        }
        if (signal.aborted) { wire.close(); throw new Fault('closed'); }
        return request(wire,identity,peer,mode,secret,resumeOnly);
    }
}

/** Resolve and claim the same single-use slot. A new ID lookup can only enter verification. */
export async function joinByID(identity: Identity, route: Route, deviceID: string, mode: Access,
                               signal: AbortSignal, pinned?: string, open = dial): Promise<Channel> {
    const id = normalizeDeviceID(deviceID);
    ensure(id && validateRoute(route).kind === 'mesh');
    ensure(id !== shortID(identity.key),'self');
    ensure(!signal.aborted,'closed');
    const wire = await open(route,signal);
    try {
        wire.expire(12000);
        await sendJSON(wire,{role:'joinID',room:id});
        const reply = await receiveJSON(wire);
        ensure(reply.status === 'paired','unavailable');
        const key = reply.publicKey;
        ensure(reply.protocol === 'foldreach/1' && typeof key === 'string' && key.length === 44 &&
            shortID(key) === id && (!pinned || key === pinned),'unauthorized');
        ensure(!signal.aborted,'closed');
        return await request(wire,identity,{key,route},mode,undefined,false,true);
    } catch (error) { wire.close(); throw error; }
}

export async function presence(identity: Identity, peer: Peer, signal: AbortSignal): Promise<boolean> {
    ensure(peer.route?.kind === 'mesh');
    const wire = await dial(peer.route,signal);
    try {
        wire.expire(6000);
        await sendJSON(wire,{role:'presence',room:identity.pair(peer.key,false)});
        return (await receiveJSON(wire)).status === 'online';
    } finally { wire.close(); }
}

type ManagedHost = {peer:string;grant:Grant;platform:string};

function registration(identity:Identity, value:ManagedHost, role:'online'|'policy') {
    const {peer,grant,platform} = value;
    ensure(grant.route.kind === 'mesh' && grant.proof && /^[a-f0-9]{64}$/.test(grant.proof),'unauthorized');
    const basic = {role,room:identity.pair(peer,true),token:grant.proof};
    if (!grant.managed) return basic;
    ensure(platform === 'linux' || platform === 'windows' || platform === 'macos','unauthorized');
    return {...basic,managed:true,hostID:fingerprint(identity.key),viewerID:fingerprint(peer),platform};
}

/** Check restrictions over a separate short-lived authenticated connection. The server can only reduce access. */
export async function policyCheck(identity:Identity, peer:string, grant:Grant, mode:Access, platform:string,
                                  signal:AbortSignal, open = dial): Promise<void> {
    ensure(grant.managed && grant.route.kind === 'mesh' && !signal.aborted,'unauthorized');
    const wire = await open(grant.route,signal);
    try {
        wire.expire(5000);
        await sendJSON(wire,registration(identity,{peer,grant,platform},'policy'));
        const reply = await receiveJSON(wire);
        ensure(!signal.aborted && reply.status === 'policy' && reply.managed === true,'unauthorized');
        ensure(limit(mode,limit(grant.access,access(reply.access))) === mode,'unauthorized');
    } finally { wire.close(); }
}

/** Only opt-in hosts disclose stable, pseudonymous device fingerprints to their coordinator. */
export async function register(identity: Identity, route: Route, signal: AbortSignal,
                               ready: () => void, credential: ManagedHost | {token: string; allowDeviceID?: boolean}, open = dial
                               ): Promise<{wire: Wire; accounts: AccountPair; cap?:Access}> {
    ensure(route.kind === 'mesh');
    const wire = await open(route,signal);
    try {
        wire.expire(12000);
        const saved = 'peer' in credential;
        const managed = saved && credential.grant.managed;
        if (saved) {
            ensure(sameRoute(route,credential.grant.route) && credential.grant.proof);
            await sendJSON(wire,registration(identity,credential,'online'));
        } else {
            ensure(/^[\x20-\x7e]{32,128}$/.test(credential.token));
            const registration = {room:fingerprint(identity.key),token:credential.token};
            await sendJSON(wire,credential.allowDeviceID
                ? {...registration,role:'hostID',publicKey:identity.key}
                : {...registration,role:'host'});
        }
        const reply = await receiveJSON(wire);
        ensure(reply.status === 'waiting' && (!managed || reply.managed === true),'unavailable');
        ready();
        while (true) {
            wire.expire(saved ? 55000 : 305000);
            const reply = await receiveJSON(wire);
            if (saved && reply.status === 'heartbeat') {
                await sendJSON(wire,{role:'pong'});
                continue;
            }
            ensure(reply.status === 'paired','unavailable');
            function account(value: unknown): Turn {
                return turn({...fields(value),server:reply.server,relayOnly:reply.relayOnly ?? false});
            }
            ensure(!managed || reply.managed === true,'unauthorized');
            return {wire,accounts:{host:account(reply.host),viewer:account(reply.viewer)},
                cap:managed ? access(reply.access) : undefined};
        }
    } catch (error) { wire.close(); throw error; }
}
