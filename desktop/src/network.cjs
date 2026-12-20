'use strict';
const net = require('node:net');
const tls = require('node:tls');
const os = require('node:os');
const {randomBytes} = require('node:crypto');
const max = 262144;
function ensure(value) { if (!value) throw Error('invalid'); }
function id(value) { ensure(typeof value === 'string' && /^[0-9a-f]{32}$/.test(value)); return value; }
function lan(address) {
    if (typeof address !== 'string' || !net.isIPv4(address)) return false;
    const [a,b] = address.split('.').map(Number);
    return a === 10 || a === 172 && b>=16 && b<=31 || a === 192 && b===168 || a===100 && b>=64 && b<=127;
}
function server(value) {
    if (typeof value !== 'string' || value.length>253) return false;
    const parts = value.split('.');
    return parts.length>1 && /^[a-z]/i.test(parts.at(-1)) && parts.every(p=>/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/i.test(p));
}
function addresses() {
    return [...new Set(Object.values(os.networkInterfaces()).flat().filter(item=>item && !item.internal && lan(item.address))
        .map(item=>item.address))].sort();
}
class Frames {
    constructor(receive) {
        this.receive = receive;
        this.header = Buffer.alloc(4);
        this.used = 0;
    }
    feed(data) {
        let offset = 0;
        while (offset < data.length) {
            const target = this.payload || this.header;
            const count = Math.min(data.length-offset,target.length-this.used);
            data.copy(target,this.used,offset,offset+count);
            this.used+=count;
            offset+=count;
            if (target.length !== this.used) continue;
            this.used = 0;
            if (target === this.header) {
                const length = target.readUInt32BE();
                ensure(length>0 && length<=max);
                this.payload = Buffer.alloc(length);
            } else {
                this.payload = undefined;
                this.receive(target);
            }
        }
    }
}

// Only fixed Foldreach service ports are reachable. LAN listeners accept on one local interface.
class Network {
    constructor(emit,options={}) {
        this.emit = emit;
        this.addresses = options.addresses || addresses;
        this.listener = options.listener || (args=>args);
        this.sockets = new Map();
        this.listeners = new Map();
    }
    track(socket,stream,waiting) {
        const record = {stream,waiting,since:performance.now()};
        this.sockets.set(socket,record);
        stream.setNoDelay(true);
        const incoming = new Frames(data=>{
            // A persistent registration receives coordinator heartbeats for its entire lifetime.
            if (performance.now() - record.since >= 60000) {
                record.count = record.bytes = 0;
                record.since = performance.now();
            }
            ensure((record.bytes+=data.length)<=2*max && ++record.count<=32);
            this.emit('wire:'+socket,data.toString('base64'));
        });
        record.count = record.bytes = 0;
        stream.on('data',data=>{
            try { incoming.feed(data); } catch { stream.destroy(); }
        });
        stream.on('error',()=>stream.destroy());
        stream.on('close',()=>{
            clearTimeout(record.timeout);
            if (this.sockets.get(socket) === record) {
                this.sockets.delete(socket);
                this.emit('wire:'+socket,null);
            }
        });
    }
    async open({socket,route}) {
        ensure(!this.sockets.has(id(socket)) && this.sockets.size<64);
        const {kind,address:host}=route;
        const mesh=kind==='mesh';
        ensure(mesh ? server(host) : kind==='lan' && lan(host));
        const stream = mesh ? tls.connect({host,port:46173,servername:host,minVersion:'TLSv1.3',rejectUnauthorized:true}) :
            net.createConnection({host,port:46172,family:4});
        this.track(socket,stream);
        return new Promise((resolve,reject)=>{
            const failed = () => { clearTimeout(timer); stream.destroy(); reject(Error('unavailable')); };
            const timer=setTimeout(failed,9500);
            stream.once('close',failed);
            stream.once(mesh ? 'secureConnect' : 'connect',()=>{
                clearTimeout(timer);
                stream.off('close',failed);
                if (!this.sockets.has(socket)) { failed(); return; }
                resolve();
            });
        });
    }
    async write({socket,data}) {
        const record = this.sockets.get(id(socket));
        ensure(record && !record.waiting && !record.stream.destroyed && record.stream.writableLength<2*max);
        ensure(typeof data==='string' && data.length<=349528);
        const payload=Buffer.from(data,'base64');
        ensure(payload.length>0 && payload.length<=max && payload.toString('base64')===data);
        const header=Buffer.alloc(4);
        header.writeUInt32BE(payload.length);
        return new Promise((resolve,reject)=>{
            record.stream.write(Buffer.concat([header,payload]),err=>err ? reject(Error('closed')) : resolve());
        });
    }
    close({socket}) {
        const record=this.sockets.get(id(socket));
        if (!record) return;
        this.sockets.delete(socket);
        clearTimeout(record.timeout);
        record.stream.destroy();
    }
    async listen({listener,address}) {
        ensure(!this.listeners.has(id(listener)) && this.listeners.size < 16 && lan(address) && this.addresses().includes(address));
        const service=net.createServer({pauseOnConnect:true},stream=>{
            if (!this.listeners.has(listener) || this.sockets.size>=64 || !lan(stream.remoteAddress) && stream.remoteAddress!=='127.0.0.1') {
                stream.destroy();
                return;
            }
            const socket=randomBytes(16).toString('hex');
            this.track(socket,stream,listener);
            this.sockets.get(socket).timeout=setTimeout(()=>stream.destroy(),5000);
            this.emit('listen:'+listener,socket);
        });
        this.listeners.set(listener,service);
        await new Promise((resolve,reject)=>{
            service.on('error',()=>{
                if (this.listeners.get(listener)===service) {
                    this.unlisten({listener});
                    this.emit('listen:'+listener,null);
                }
                reject(Error('unavailable'));
            });
            service.listen(this.listener({host:address,port:46172,exclusive:true}),()=>{
                if (this.listeners.get(listener)!==service) {service.close(); reject(Error('closed'));return;}
                resolve();
            });
        });
    }
    accept({socket}) {
        const record=this.sockets.get(id(socket));
        ensure(record && record.waiting && this.listeners.has(record.waiting));
        clearTimeout(record.timeout);
        record.waiting=undefined;
        record.stream.resume();
    }
    unlisten({listener}) {
        const service=this.listeners.get(id(listener));
        this.listeners.delete(listener);
        service?.close();
        for (const [socket,record] of this.sockets) if (record.waiting===listener) this.close({socket});
    }
    shutdown() {
        for (const listener of this.listeners.keys()) this.unlisten({listener});
        for (const socket of this.sockets.keys()) this.close({socket});
    }
}
module.exports = {Network,Frames,lan,server,addresses,id};
