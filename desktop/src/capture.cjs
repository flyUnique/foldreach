'use strict';
const {spawn,execFile} = require('node:child_process');
const {promisify}=require('node:util');
const execute=promisify(execFile);
const {createInterface} = require('node:readline');
const {id} = require('./network.cjs');

function ensure(ok) { if (!ok) throw Error('permission'); }
function start(executable,role,bounds) {
    const args=bounds ? [role,[bounds.x,bounds.y,bounds.width,bounds.height].join(',')] : [role];
    const child = spawn(executable,args,{stdio:['pipe','pipe','ignore'],windowsHide:true,shell:false});
    child.stdin.on('error',()=>{});
    child.stdout.on('error',()=>{});
    return child;
}
function finish(child) {
    if (!child || child.exitCode!==null || child.signalCode) return;
    if (!child.stdin.destroyed) child.stdin.end();
    return new Promise(resolve=>{
        const timeout = setTimeout(()=>{ if (child.exitCode === null) child.kill(); },1200);
        timeout.unref();
        child.once('close',()=>{clearTimeout(timeout);resolve();});
    });
}

// An unavailable observer falls back to the sender's normal frame statistics.
function observeChanges(executable,change) {
    const child=start(executable,'activity');
    child.once('error',()=>{});
    const lines=createInterface({input:child.stdout});
    lines.on('line',line=>{
        if(line==='true' || line==='false') change(line==='true');
    });
    return ()=>{lines.close();return finish(child);};
}

// Allow one second for startup, then flush 100 ms after each sound. Suppress
// only bit-exact silence here so it never needs base64 or renderer IPC.
const quietBlock=Buffer.alloc(640);
class MonitorBlocks {
    constructor(send) {
        this.send=send;
        this.bytes=Buffer.alloc(0);
        this.remaining=50;
    }
    push(chunk) {
        let bytes=this.bytes.length ? Buffer.concat([this.bytes,chunk]) : chunk;
        // Bound latency after a suspended process. Keep the newest complete
        // block and any partial samples belonging to the next one.
        if(bytes.length>6400) bytes=bytes.subarray(Math.floor(bytes.length/640)*640-640);
        while(bytes.length>=640) {
            const block=bytes.subarray(0,640);
            bytes=bytes.subarray(640);
            if(block.equals(quietBlock)) {
                if(!this.remaining) continue;
                this.remaining--;
            } else this.remaining=5;
            this.send(block.toString('base64'));
        }
        this.bytes=bytes;
    }
}
class Watcher {
    constructor(executable,changed) {
        this.path=executable;
        this.changed=changed;
        this.status={unlocked:false,canControl:false};
        this.launch();
    }
    set(next) {
        if (this.status.unlocked===next.unlocked && this.status.canControl===next.canControl && this.status.portal===next.portal) return;
        this.status=next;
        this.changed();
    }
    launch() {
        if (this.stopped) return;
        const child=this.child=start(this.path,'watch');
        const reject=()=>{
            if (this.child!==child) return;
            this.child=undefined;
            finish(child);
            clearTimeout(this.expiry);
            this.set({unlocked:false,canControl:false});
            if (!this.stopped) this.retry=setTimeout(()=>this.launch(),3500);
        };
        child.once('error',reject);
        child.once('close',reject);
        this.expiry=setTimeout(reject,4800);
        createInterface({input:child.stdout}).on('line',line=>{
            if (this.child!==child) return;
            try {
                const data=JSON.parse(line);
                clearTimeout(this.expiry);
                this.expiry=setTimeout(reject,4800);
                const portal=data.portal===true;
                this.set({portal,unlocked:data.unlocked===true,canControl:!portal && data.canControl===true && data.unlocked===true});
            } catch { reject(); }
        });
    }
    close() {
        this.stopped=true;
        clearTimeout(this.retry);
        clearTimeout(this.expiry);
        finish(this.child);
        this.child=undefined;
    }
}

class Capture {
    constructor({executable,display,displays,sources,status,failed,samples,physical,observe,activity}) {
        Object.assign(this,{executable,display,displays,sources,status,failed,samples,physical,observe,activity});
    }
    list() {return this.displays?this.displays():[this.display()];}
    valid(current) {
        const state=this.status();
        return current && this.active===current && state.unlocked && (!current.control || state.canControl) &&
            current.portal===!!state.portal && current.display===this.list()[current.index]?.id;
    }
    require(session,stage) {
        const current=this.active;
        ensure(this.valid(current) && current.session===id(session) && current.stage===stage);
        return current;
    }
    prepare({session,control,index=0,displays=false,audio=false}) {
        const state=this.status();
        const list=this.list();
        ensure(!this.active && typeof control==='boolean' && state.unlocked && (!control || state.canControl));
        ensure(typeof displays==='boolean' && typeof audio==='boolean' && (control || !displays && !audio));
        ensure(Number.isInteger(index) && index>=0 && index<list.length && index<64 && (index===0 || displays));
        ensure(!state.portal || (!control && !audio && !displays && index===0));
        const {id:display,size}=list[index];
        const rect=control && list.length>1 ? this.physical?.(list[index]):undefined;
        const loopback=audio && process.platform==='win32';
        this.active={session:id(session),display,control,index,rect,audio,loopback,portal:!!state.portal,stage:'prepared'};
        const current=this.active;
        current.timeout=setTimeout(()=>this.fail(current),48000);
        current.timeout.unref();
        return {...size,scaleFactor:state.portal?undefined:list[index].scaleFactor,count:displays?Math.min(list.length,64):1,loopback};
    }
    async capture({session}) {
        const current=this.require(session,'prepared');
        current.stage='selecting';
        const sources=await this.sources();
        ensure(this.valid(current));
        ensure(!current.portal || sources.length===1);
        const source=sources.find(item=>item.display_id===String(current.display)) ||
            (sources.length===1 && !current.index && (this.status().portal ||
                this.list().length===1 && !sources[0].display_id) && sources[0]);
        ensure(source && source.id?.startsWith('screen:'));
        current.source=source;
        current.stage='requested';
    }
    source() {
        const current=this.active;
        ensure(this.valid(current) && current.stage==='requested');
        current.stage='issued';
        const source=current.source;
        current.source=undefined;
        return source;
    }
    async activate({session}) {
        const current=this.require(session,'issued');
        current.stage='activating';
        if (current.control) {
            const child=current.child=start(this.executable,'control',current.rect);
            await new Promise((resolve,reject)=>{
                const fail=()=>{ this.fail(current); reject(Error('permission')); };
                const timer=setTimeout(fail,4000);
                child.once('error',fail);
                child.once('close',fail);
                createInterface({input:child.stdout}).once('line',line=>{
                    clearTimeout(timer);
                    if (line!=='ready' || !this.valid(current)) { fail(); return; }
                    resolve();
                });
            });
            ensure(this.valid(current));
            current.pulse=setInterval(()=>{
                if (!this.valid(current) || child.stdin.destroyed || !child.stdin.write('ping\n')) this.fail(current);
            },1000);
        }
        clearTimeout(current.timeout);
        current.stage='active';
        if(this.observe && !current.portal && this.list().length===1) {
            current.stopObserver=this.observe(idle=>{
                if(this.valid(current) && current.stage==='active') this.activity(session,idle);
            });
        }
    }
    stopSound(current) {
        const sound=current.sound;
        current.sound=undefined;
        if(sound) { sound.stdout.destroy();sound.kill(); }
    }
    async sound({session,enabled}) {
        const current=this.require(session,'active');
        ensure(process.platform==='linux' && current.control && current.audio && typeof enabled==='boolean');
        if(!enabled) { this.stopSound(current);return; }
        ensure(!current.sound);
        // Resolve a named sink monitor only. Never open the default capture source.
        const result=await execute('/usr/bin/pactl',['get-default-sink'],{timeout:2000,maxBuffer:4096});
        const sink=result.stdout.trim();
        ensure(/^[A-Za-z0-9_.:-]{1,240}$/.test(sink));
        const listing=await execute('/usr/bin/pactl',['--format=json','list','sources'],{timeout:2500,maxBuffer:1048576});
        const monitor=JSON.parse(listing.stdout).find(source=>source.name===sink+'.monitor' &&
            (source.monitor_source===sink || source.properties?.['device.class']==='monitor'));
        ensure(monitor && this.valid(current) && !current.sound);
        const sound=current.sound=spawn('/usr/bin/parec',[
            '--raw','--device='+sink+'.monitor','--format=s16le','--rate=16000','--channels=1',
            '--latency-msec=30','--client-name=Foldreach','--stream-name=Foldreach'
        ],{stdio:['ignore','pipe','ignore'],shell:false});
        return new Promise((resolve,reject)=>{
            let started=false;
            const blocks=new MonitorBlocks(encoded=>{
                if(!started) { clearTimeout(timer);started=true;resolve(); }
                this.samples(session,encoded);
            });
            const fail=()=>{
                clearTimeout(timer);
                if(current.sound===sound) {
                    this.stopSound(current);
                    if(started && this.active===current) this.samples(session,null);
                }
                if(!started) reject(Error('unavailable'));
            };
            const timer=setTimeout(fail,4000);
            sound.once('error',fail);
            sound.once('close',fail);
            sound.stdout.on('error',fail);
            sound.stdout.on('data',chunk=>{
                if(!this.valid(current) || current.sound!==sound) {fail();return;}
                blocks.push(chunk);
            });
        });
    }
    input({session,input}) {
        const current=this.require(session,'active');
        ensure(current.control && current.child && !current.child.stdin.destroyed && input && typeof input==='object');
        const line=JSON.stringify(input);
        ensure(Buffer.byteLength(line)<=1024);
        if (!current.child.stdin.write(line+'\n')) { this.fail(current); throw Error('busy'); }
    }
    stop({session}) {
        const current=this.active;
        if (!current || current.session!==session) return;
        this.active=undefined;
        clearTimeout(current.timeout);
        clearInterval(current.pulse);
        this.stopSound(current);
        return Promise.all([finish(current.child),current.stopObserver?.()]).then(()=>{});
    }
    fail(current) {
        if (!current || this.active!==current) return;
        this.stop(current);
        this.failed(current.session);
    }
    end() { if (this.active) this.stop(this.active); }
    sync() { if (this.active && !this.valid(this.active)) this.fail(this.active); }
}
module.exports = {Capture,Watcher,observeChanges,MonitorBlocks};
