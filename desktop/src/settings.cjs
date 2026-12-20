'use strict';
const fs=require('node:fs');
const path=require('node:path');
const {id,lan,server}=require('./network.cjs');

function ensure(ok) {if(!ok) throw Error('invalid');}
function validName(name) {
    return typeof name==='string' && !!name && Buffer.byteLength(name)<=160 && Buffer.from(name).toString()===name &&
        !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\\/:*?"<>|]/u.test(name) && !/^[.\s]|[.\s]$/.test(name) &&
        !/^(con|prn|aux|nul|conin\$|conout\$|com\p{N}|lpt\p{N}) *(?:[.]|$)/iu.test(name);
}

// One document in volatile memory per window. The local system dialog owns the destination.
class SaveDialog {
    constructor(choose) {this.choose=choose;}
    clear() {
        if(this.current) {
            clearTimeout(this.current.timeout);
            this.current.buffer.fill(0);
            this.current=undefined;
        }
    }
    saveStart({fileID,name,size}) {
        ensure(!this.current && validName(name) && Number.isInteger(size) && size>0 && size<=33554432);
        const current=this.current={fileID:id(fileID),name,buffer:Buffer.alloc(size),used:0};
        current.timeout=setTimeout(()=>{if(this.current===current) this.clear();},180000);
        current.timeout.unref();
        return true;
    }
    saveChunk({fileID,offset,data}) {
        const job=this.current;
        ensure(job && !job.waiting && job.fileID===id(fileID) && offset===job.used && typeof data==='string' &&
            data.length>0 && data.length<=262144);
        const bytes=Buffer.from(data,'base64');
        try {
            ensure(bytes.length && bytes.toString('base64')===data && bytes.length<=job.buffer.length-job.used);
            bytes.copy(job.buffer,job.used);
            job.used+=bytes.length;
            return true;
        } finally {bytes.fill(0);}
    }
    async saveFinish({fileID}) {
        const job=this.current;
        ensure(job && job.fileID===id(fileID) && !job.waiting && job.used===job.buffer.length);
        job.waiting=true;
        try {
            const file=await this.choose(job.name);
            if(!file || this.current!==job) return false;
            ensure(path.isAbsolute(file) && validName(path.basename(file)));
            const handle=await fs.promises.open(file,'wx',0o600);
            let ok=false;
            try {
                ensure(this.current===job);
                await handle.writeFile(job.buffer);
                await handle.sync();
                ok=this.current===job;
                return ok;
            } finally {
                const stat=await handle.stat().catch(()=>undefined);
                await handle.close();
                if(!ok && stat) {
                    const disk=await fs.promises.lstat(file).catch(()=>undefined);
                    if(disk && disk.ino===stat.ino && disk.dev===stat.dev) await fs.promises.unlink(file);
                }
            }
        } finally {if(this.current===job) this.clear();}
    }
    saveCancel({fileID}) {if(this.current?.fileID===fileID) this.clear();return true;}
}

/** User-scoped and visible at login. Never modify unrelated desktop entries. */
class LoginItem {
    constructor({platform,app,path:executable,config}) {
        this.windows=platform==='win32';
        this.app=app;
        this.executable=executable;
        if(!this.windows) this.file=path.join(config,'autostart','org.foldreach.desktop');
    }
    entry() {
        ensure(path.isAbsolute(this.executable) && !/[\u0000-\u001f\u007f]/.test(this.executable));
        const item=this.executable.replaceAll('%','%%').replace(/(["\\`$])/g,'\\$1').replaceAll('\\','\\\\');
        return ['[Desktop Entry]','Type=Application','Name=Foldreach','Terminal=false',
            'X-Foldreach-Owner=org.foldreach.desktop','Exec="'+item+'"',''].join('\n');
    }
    prior() {
        const stat=fs.lstatSync(this.file,{throwIfNoEntry:false});
        if(!stat) return null;
        ensure(stat.isFile() && stat.nlink===1 && stat.size<16384 && stat.uid===process.getuid());
        const content=fs.readFileSync(this.file,'utf8');
        ensure(content.includes('\nX-Foldreach-Owner=org.foldreach.desktop\n'));
        return content;
    }
    active() {
        try {
            if(this.windows) return this.app.getLoginItemSettings({path:this.executable}).openAtLogin;
            return this.prior()===this.entry();
        } catch { return false; }
    }
    set(enabled) {
        ensure(typeof enabled==='boolean');
        if(this.windows) this.app.setLoginItemSettings({openAtLogin:enabled,path:this.executable});
        else {
            const prior=this.prior();
            if(enabled) {
                const entry=this.entry();
                if(prior!==entry) {
                    const dir=path.dirname(this.file);
                    fs.mkdirSync(dir,{mode:0o700,recursive:true});
                    const stat=fs.lstatSync(dir);
                    ensure(stat.isDirectory() && stat.uid===process.getuid() && !(stat.mode&0o022));
                    const stage=fs.mkdtempSync(path.join(dir,'.foldreach-'));
                    const next=path.join(stage,'entry');
                    try {
                        fs.writeFileSync(next,entry,{mode:0o600,flag:'wx'});
                        if(prior===null) fs.linkSync(next,this.file);
                        else {ensure(this.prior()===prior);fs.renameSync(next,this.file);}
                    } finally {fs.rmSync(stage,{force:true,recursive:true});}
                }
            } else if(prior!==null) fs.unlinkSync(this.file);
        }
        const active=this.active();
        ensure(active===enabled);
        return active;
    }
}

// Configure the renderer before app readiness. Leave launcher overrides untouched.
function configureRenderer(commandLine) {
    if(!commandLine.hasSwitch('js-flags')) commandLine.appendSwitch('js-flags','--optimize-for-size');
    if(!commandLine.hasSwitch('force-fieldtrials')) {
        // Keep the interactive playout hint. Allow a modest burst for a
        // changed screen. Drain long queues without forcing a minimum bitrate.
        const delay='min_ms:0,max_ms:100';
        commandLine.appendSwitch('force-fieldtrials',
            `WebRTC-ForceSendPlayoutDelay/${delay}/WebRTC-ForcePlayoutDelay/${delay}/`+
            'WebRTC-ProbingScreenshareBwe/1.18,210,80,40,-60,3/');
    }
}

function canRecover(reason,events,now=Date.now()) {
    return (reason==='crashed' || reason==='oom') && events.filter(at=>at>now-120000).length<2;
}
function viewerState(book,key) {
    const peer=book.peers.find(item=>item.key===key);
    const route=peer?.route;
    ensure(typeof key==='string' && /^[a-zA-Z0-9+/]{43}=$/.test(key) && route &&
        (route.kind==='lan'?lan(route.address):route.kind==='mesh' && server(route.address)));
    return {version:2,revision:1,seed:book.seed,paused:true,peers:[{key,route:{kind:route.kind,address:route.address}}],history:[]};
}

module.exports={SaveDialog,LoginItem,canRecover,configureRenderer,viewerState,validName};
