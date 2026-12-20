'use strict';
const dgram=require('node:dgram');
const os=require('node:os');
const {isIPv4}=require('node:net');
const {createHash}=require('node:crypto');
const {lan}=require('./network.cjs');
const group='224.0.0.251';
const service='_foldreach._tcp.local';
const ensure=ok=>{if(!ok) throw Error('invalid');};
const ipv4=host=>Buffer.from(host.split('.').map(Number)).readUInt32BE();
const hostAddress=value=>u32(value).join('.');
const names=/^FR-[a-f0-9]{24}$/;
function nameOf(key) {
    ensure(typeof key==='string' && /^[a-zA-Z0-9+/]{43}=$/.test(key));
    return 'FR-'+createHash('sha256').update(Buffer.from(key,'base64')).digest('hex').slice(0,24);
}
function locals(interfaces) {
    return Object.entries(interfaces).flatMap(([name,entries])=>(entries||[])
        .filter(item=>!item.internal && item.family==='IPv4' && lan(item.address) && isIPv4(item.netmask))
        .map(item=>({...item,name})));
}
function adapters(interfaces=os.networkInterfaces()) {
    const result={};
    for(const {name,address,mac} of locals(interfaces)) {
        if(!mac || mac==='00:00:00:00:00:00') continue;
        result[address]=createHash('sha256').update('foldreach/local-interface/1\0'+name+'\0'+mac).digest('hex');
    }
    return result;
}
function scope(iface,remote) {
    if(!lan(remote) || !lan(iface.address) || iface.internal || remote===iface.address || !isIPv4(iface.netmask)) return false;
    const local=ipv4(iface.address),mask=ipv4(iface.netmask),address=ipv4(remote);
    const hostmask=~mask>>>0;
    return hostmask>2 && hostmask<=0xffffff && !(hostmask&(hostmask+1)) && (address&mask)===(local&mask) &&
        (address&hostmask)!==0 && (address&hostmask)!==hostmask;
}

function broadcast(source,destination,frame) {
    return new Promise((resolve,reject)=>{
        const socket=dgram.createSocket('udp4');
        const done=error=>{
            clearTimeout(expiry);
            try{socket.close();} catch {}
            if(error) reject(Error('unavailable'));else resolve();
        };
        const expiry=setTimeout(()=>done(true),1800);
        socket.on('error',done);
        socket.bind(0,source,()=>{
            try {socket.setBroadcast(true);socket.setTTL(1);socket.send(frame,9,destination,done);}
            catch {done(true);}
        });
    });
}

class Wake {
    constructor(interfaces=os.networkInterfaces,send=broadcast) {
        this.interfaces=interfaces;
        this.send=send;
        this.last=-Infinity;
    }
    async request(peer) {
        ensure(peer?.route?.kind==='lan' && typeof peer.mac==='string' &&
            /^(?:[a-f0-9]{2}:){5}[0-9a-f]{2}$/i.test(peer.mac) && performance.now()-this.last>=3000);
        const options=locals(this.interfaces()).filter(item=>scope(item,peer.route.address));
        ensure(options.length===1);
        const {address,netmask}=options[0];
        const destination=hostAddress(ipv4(address)|~ipv4(netmask));
        const mac=Buffer.from(peer.mac.replaceAll(':',''),'hex');
        ensure(!(mac[0]&1) && mac.some(value=>value!==0) && lan(destination) && !/^100\./.test(destination));
        this.last=performance.now();
        await this.send(address,destination,Buffer.concat([Buffer.alloc(6,0xff),...Array(16).fill(mac)]));
    }
}

function u16(v) {const b=Buffer.alloc(2);b.writeUInt16BE(v);return b;}
function u32(v) {const b=Buffer.alloc(4);b.writeUInt32BE(v>>>0);return b;}
function dns(name) {
    return Buffer.concat([...name.split('.').map(label=>Buffer.concat([Buffer.from([Buffer.byteLength(label)]),Buffer.from(label)])),Buffer.alloc(1)]);
}
function query() {
    return Buffer.concat([Buffer.from('000000000001000000000000','hex'),dns(service),u16(12),u16(1)]);
}
function advertisement(name,address,ttl=120) {
    ensure(names.test(name) && lan(address));
    const host=name+'.local',instance=name+'.'+service;
    const rr=(domain,type,body)=>Buffer.concat([dns(domain),u16(type),u16(type===12?1:0x8001),u32(ttl),u16(body.length),body]);
    return Buffer.concat([Buffer.from('000084000000000400000000','hex'),
        rr(service,12,dns(instance)),rr(instance,33,Buffer.concat([Buffer.alloc(4),u16(46172),dns(host)])),
        rr(instance,16,Buffer.alloc(1)),rr(host,1,u32(ipv4(address)))]);
}

/** Bounded DNS-SD subset. Follow only backwards pointers and cap total label work. */
function parse(data) {
    ensure(Buffer.isBuffer(data) && data.length>=12 && data.length<=9000);
    const read=i=>data.readUInt16BE(i);
    const flags=read(2),questions=read(4),count=read(6)+read(8)+read(10);
    ensure(!(flags&0x7a0f) && questions+count<=96);
    let offset=12,budget=2048;
    function domain() {
        let pos=offset,jumped=false,length=0;
        const labels=[];
        for(;;){
            ensure(--budget>=0 && pos<data.length);
            const size=data[pos];
            if((size&0xc0)===0xc0) {
                const back=read(pos)&0x3fff;
                ensure(back>=12 && back<pos);
                if(!jumped) offset=pos+2;
                jumped=true;pos=back;continue;
            }
            pos++;
            if(!size) break;
            length+=size+1;
            ensure(size<=63 && pos+size<=data.length && length<=254);
            const label=data.subarray(pos,pos+size).toString('utf8');
            ensure(!label.includes('.') && !label.includes('\0'));
            labels.push(label.toLowerCase());
            pos+=size;
        }
        if(!jumped) offset=pos;
        return labels.join('.');
    }
    const ask=[],rr=[];
    for(let i=0;i<questions;i++) {
        const name=domain();
        const type=read(offset),kind=read(offset+2)&0x7fff;
        if(kind===1 || kind===255) ask.push({name,type});
        offset+=4;
    }
    for(let i=0;i<count;i++) {
        const name=domain(),type=read(offset),kind=read(offset+2)&0x7fff;
        const ttl=data.readUInt32BE(offset+4),size=read(offset+8);
        offset+=10;
        const end=offset+size;
        ensure(end<=data.length);
        if(kind===1 && ttl>0) {
            if(type===1 && size===4) rr.push({type,name,address:data.subarray(offset,end).join('.')});
            if(type===33 && size>=7) {
                const port=read(offset+4);
                offset+=6;
                const destination=domain();
                ensure(offset===end);
                rr.push({type,name,port,destination});
            }
        }
        offset=end;
    }
    ensure(offset===data.length);
    return {reply:!!(flags&0x8000),ask,rr};
}
function answer(data,name) {
    try {
        const {reply,ask}=parse(data);
        const instance=name.toLowerCase();
        return !reply && ask.some(q=>(
            q.name===service && [12,255].includes(q.type) ||
            q.name===instance+'.'+service && [16,33,255].includes(q.type) ||
            q.name===instance+'.local' && [1,255].includes(q.type)));
    } catch {return false;}
}
function records(data,source,iface,allowed) {
    const result=new Map();
    if(!scope(iface,source)) return result;
    try {
        const {reply,rr}=parse(data);
        if(!reply) return result;
        for(const srv of rr) {
            if(srv.type!==33 || srv.port!==46172 || !srv.name.endsWith('.'+service) ||
                !srv.destination.endsWith('.local')) continue;
            const name='FR-'+srv.name.slice(3,27);
            if(srv.name!==name.toLowerCase()+'.'+service || !allowed.has(name)) continue;
            const addresses=rr.filter(item=>item.type===1 && item.name===srv.destination);
            if(!addresses.length || addresses.some(item=>item.address===source)) result.set(name,source);
        }
    } catch { /* Ignore packets that cannot be resolved locally. */ }
    return result;
}

function multicast(iface,received,ready) {
    const socket=dgram.createSocket({type:'udp4',reuseAddr:true});
    let live=false,closed=false;
    const send=packet=>{
        if(!live) return;
        try {socket.send(packet,5353,group,()=>{});} catch {}
    };
    const close=()=>{
        if(closed) return;
        closed=true;live=false;
        try{socket.close();}catch {}
    };
    socket.on('error',close);
    socket.on('message',(data,remote)=>{
        if(live && remote.port===5353 && scope(iface,remote.address)) received(data,remote.address,send);
    });
    socket.bind(5353,'0.0.0.0',()=>{
        try {
            if(closed) return;
            socket.addMembership(group,iface.address);
            socket.setMulticastInterface(iface.address);
            socket.setMulticastTTL(255);
            socket.setMulticastLoopback(false);
            live=true;ready(send);
        } catch {close();}
    });
    return close;
}

/** Only voluntary advertisements outlive a short browse. Neither operation opens a TCP connection. */
class Discovery {
    constructor(network=os.networkInterfaces) {
        this.network=network;
        this.listening=new Map();
        this.browsing=new Set();
    }
    announce(listener,address,name) {
        const iface=locals(this.network()).find(item=>item.address===address);
        if(!iface || !names.test(name) || this.listening.has(listener)) return;
        const packet=advertisement(name,address);
        let last=-Infinity,periodic,goodbye;
        const close=multicast(iface,(data,_,send)=>{
            if(performance.now()-last>=400 && answer(data,name)) {
                last=performance.now();send(packet);
            }
        },send=>{
            send(packet);
            periodic=setInterval(()=>send(packet),60000);
            goodbye=()=>send(advertisement(name,address,0));
        });
        this.listening.set(listener,()=>{
            clearInterval(periodic);goodbye?.();close();
            this.listening.delete(listener);
        });
    }
    remove(listener) { this.listening.get(listener)?.(); }
    browse(peers) {
        const allowed=new Set(peers.filter(p=>p.route?.kind==='lan').map(p=>nameOf(p.key)));
        if(!allowed.size || this.browsing.size) return Promise.resolve([]);
        return new Promise(resolve=>{
            const seen=new Map(),closers=[],conflict=new Set();
            const complete=()=>{
                if(!this.browsing.delete(complete)) return;
                for(const close of closers) close();
                clearTimeout(timer);
                resolve([...seen].filter(([name])=>!conflict.has(name)));
            };
            this.browsing.add(complete);
            const timer=setTimeout(complete,1750);
            for(const iface of locals(this.network()).slice(0,10)) {
                let count=0;
                closers.push(multicast(iface,(data,source)=>{
                    if(++count>150) return;
                    for(const [name,address] of records(data,source,iface,allowed)) {
                        if(seen.has(name) && seen.get(name)!==address) conflict.add(name);
                        seen.set(name,address);
                    }
                },send=>{
                    send(query());
                    const retry=setTimeout(()=>send(query()),800);
                    closers.push(()=>clearTimeout(retry));
                }));
            }
        });
    }
    close() {
        for(const cancel of this.browsing) cancel();
        for(const cancel of this.listening.values()) cancel();
    }
}

module.exports={Discovery,Wake,adapters,scope,nameOf,answer,query,parse,advertisement,records};
