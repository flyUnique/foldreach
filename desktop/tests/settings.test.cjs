const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {SaveDialog,LoginItem,canRecover,viewerState,validName}=require('../src/settings.cjs');
const {ViewerWindows}=require('../src/viewer.cjs');

const fileID='a'.repeat(32),name='样本.bin';
function folder(t) {
    const dir=fs.mkdtempSync(path.join(os.tmpdir(),'fr-settings-'));
    t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
    return dir;
}
test('native save only uses a local choice, rejects overwrite and clears partial data',async t=>{
    const root=folder(t);
    const file=path.join(root,name);
    const f=new SaveDialog(async proposed=>{assert.equal(proposed,name);return file;});
    assert.throws(()=>f.saveStart({fileID,name:'../escape',size:3}));
    f.saveStart({fileID,name,size:3});
    const partial=f.current.buffer;
    f.saveChunk({fileID,data:'AQI=',offset:0});
    assert.throws(()=>f.saveChunk({fileID,data:'Aw==',offset:0}));
    f.clear();
    assert.ok(partial.every(x=>!x));
    const save=async()=>{
        f.saveStart({fileID,name,size:3});
        f.saveChunk({fileID,data:'AQID',offset:0});
        return f.saveFinish({fileID});
    };
    assert.equal(await save(),true);
    assert.deepEqual(fs.readFileSync(file),Buffer.from([1,2,3]));
    await assert.rejects(save());
    assert.deepEqual(fs.readFileSync(file),Buffer.from([1,2,3]));
    for(const value of ['.bashrc','CON.txt','a<b','b/c','x\u202e.exe','a:stream','a.','lpt1']) assert.equal(validName(value),false);
});
test('save dialog closed with session never completes against a new ticket',async t=>{
    const file=path.join(folder(t),name);
    let choose;
    const f=new SaveDialog(()=>new Promise(resolve=>{choose=resolve;}));
    f.saveStart({fileID,name,size:3});
    f.saveChunk({fileID,data:'AQID',offset:0});
    const waiting=f.saveFinish({fileID});
    f.clear();
    choose(file);
    assert.equal(await waiting,false);
    assert.equal(fs.existsSync(file),false);
});
test('XDG startup requires explicit enable and never replaces external settings',t=>{
    const root=folder(t);
    const item=new LoginItem({platform:'linux',config:root,path:'/home/QA 1/50%/foldreach'});
    assert.equal(item.active(),false);
    assert.equal(fs.readdirSync(root).length,0);
    assert.equal(item.set(true),true);
    assert.ok(fs.readFileSync(item.file,'utf8').includes('Exec="/home/QA 1/50%%/foldreach"'));
    assert.equal(item.set(false),false);
    fs.writeFileSync(item.file,'[Desktop Entry]\nExec=another\n');
    assert.throws(()=>item.set(true));
    assert.throws(()=>item.set(false));
    assert.equal(item.active(),false);
    assert.throws(()=>new LoginItem({platform:'linux',config:root,path:'/a\nExec=touch'}).set(true));
});
test('Windows login item toggles the current executable only on request',t=>{
    let state=false;
    const app={setLoginItemSettings:data=>{state=data.openAtLogin;},getLoginItemSettings:()=>({openAtLogin:state})};
    const item=new LoginItem({platform:'win32',app,path:'C:/app/Foldreach.exe'});
    assert.equal(item.active(),false);
    assert.equal(item.set(true),true);
    assert.equal(item.set(false),false);
});
test('auxiliary window gets only its viewer peer, never inbound grants, addresses or activity for others',()=>{
    const key=Buffer.alloc(32,34).toString('base64');
    const route={kind:'lan',address:'10.1.2.3'};
    const book={version:2,revision:12,seed:Buffer.alloc(32,1).toString('base64'),
        peers:[{key,route,grant:{route,access:'control'},mac:'00:01:02:03:04:05'},{key:'other'}],history:[{}]};
    const aux=viewerState(book,key);
    assert.deepEqual(aux.peers,[{key,route}]);
    assert.equal(aux.paused,true);
    assert.deepEqual(aux.history,[]);
    assert.throws(()=>viewerState(book,'other'));
});
test('an auxiliary window can only refresh its pinned host while active and unlocked',async()=>{
    const started=[];
    let unlocked=true;
    const viewers=new ViewerWindows({status:()=>({unlocked}),connected:(key,route)=>started.push({key,route})});
    const unit={key:'paired',route:{kind:'lan',address:'192.168.1.20'}};
    const report={op:'viewerConnected',key:'other',route:{kind:'lan',address:'192.168.1.21'}};
    viewers.active.set(unit.key,unit);
    await viewers.dispatch(unit,report);
    unlocked=false;
    await assert.rejects(viewers.dispatch(unit,report));
    unlocked=true;
    viewers.active.delete(unit.key);
    await assert.rejects(viewers.dispatch(unit,report));
    assert.deepEqual(started,[unit]);
});
test('rate limit renderer recovery and never restart after quit, manual stop or bad code',()=>{
    assert.ok(canRecover('crashed',[],10000));
    assert.equal(canRecover('clean-exit',[],10000),false);
    assert.equal(canRecover('killed',[],10000),false);
    assert.equal(canRecover('integrity-failure',[],10000),false);
    assert.equal(canRecover('oom',[9000,9500],10000),false);
    assert.ok(canRecover('oom',[9000,9500],200000));
});

function rendererFlags(initial=[]) {
    const {configureRenderer}=require('../src/settings.cjs');
    const flags=new Map(initial);
    configureRenderer({
        hasSwitch:key=>flags.has(key),
        appendSwitch:(key,value)=>{assert.equal(flags.has(key),false);flags.set(key,value);}
    });
    return flags;
}

test('desktop renderer prefers a smaller heap unless the launcher supplied engine flags',()=>{
    assert.equal(rendererFlags().get('js-flags'),'--optimize-for-size');
    assert.equal(rendererFlags([['js-flags','--custom']]).get('js-flags'),'--custom');
});

test('desktop video limits playout delay independently of V8 flags and respects launcher overrides',()=>{
    const trials='force-fieldtrials';
    const expected='WebRTC-ForceSendPlayoutDelay/min_ms:0,max_ms:100/WebRTC-ForcePlayoutDelay/min_ms:0,max_ms:100/'+
        'WebRTC-ProbingScreenshareBwe/1.18,210,80,40,-60,3/';
    assert.equal(rendererFlags().get(trials),expected);
    assert.equal(rendererFlags([['js-flags','--custom']]).get(trials),expected);
    const custom=rendererFlags([[trials,'Custom/Enabled/']]);
    assert.equal(custom.get(trials),'Custom/Enabled/');
    assert.equal(custom.get('js-flags'),'--optimize-for-size');
});
