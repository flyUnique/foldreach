'use strict';
const {app,BrowserWindow,dialog,shell,Tray,Menu,protocol,powerMonitor,ipcMain,nativeImage,screen,desktopCapturer,safeStorage,session} = require('electron');
const path = require('node:path');
const fs = require('node:fs/promises');
const {Network,addresses,id} = require('./network.cjs');
const {Capture,Watcher,observeChanges} = require('./capture.cjs');
const {BookStore} = require('./book.cjs');
const {SaveDialog,LoginItem,canRecover,configureRenderer}=require('./settings.cjs');
const {Discovery,Wake,adapters}=require('./lan.cjs');
const {ViewerWindows}=require('./viewer.cjs');
const {available:availableProtocols,launchNative,probeNative}=require('./protocols.cjs');

const windows = process.platform === 'win32';
const macos = process.platform === 'darwin';
const url='foldreach://app/index.html';
const icon=path.join(__dirname,'client','icon.png');
const executable=path.join(__dirname,'native','foldreach-input'+(windows?'.exe':''));
const files=new Map([
    ['index.html','text/html; charset=utf-8'],['icon.png','image/png'],['app.css','text/css; charset=utf-8'],
    ['app.js','text/javascript; charset=utf-8'],['tap.js','text/javascript; charset=utf-8'],['NOTICE.txt','text/plain; charset=utf-8']
]);
let win,tray,capture,watcher,network,book,saves,login,updater,offer,viewers;
let updateJob;
const restarts=[];
const nearby=new Discovery(),wake=new Wake();
const platform=windows?'windows':macos?'macos':'linux';
let suspended=false,locked=false,quitting=false;
let state={};

app.setName('Foldreach');
configureRenderer(app.commandLine);
if (windows) app.setAppUserModelId('org.foldreach.desktop');
protocol.registerSchemesAsPrivileged([{scheme:'foldreach',privileges:{standard:true,secure:true,supportFetchAPI:true}}]);
if (!app.requestSingleInstanceLock()) app.quit();
else {
    app.on('second-instance',show);
    app.whenReady().then(start).catch(()=>{ process.stderr.write('Foldreach could not start.\n'); app.quit(); });
}

function mainFrame(frame) {
    return win && !win.isDestroyed() && frame && frame === win.webContents.mainFrame && frame.url===url;
}
function deliver(payload) {
    if (!win || win.isDestroyed() || win.webContents.isDestroyed() || win.webContents.getURL()!==url) return;
    win.webContents.send('foldreach:reply',Buffer.from(JSON.stringify(payload)).toString('base64'));
}
function emit(topic,value=null) { deliver({topic,value}); }
function status() {
    return !locked && !suspended && watcher ? watcher.status : {unlocked:false,canControl:false};
}
function show() {
    if (!win || win.isDestroyed()) return;
    if (win.isMinimized()) win.restore();
    win.show();
    win.focus();
}
function stop(pause=false) {
    capture.end();
    nearby.close();
    network.shutdown();
    emit(pause ? 'pause' : 'stop');
}
function updateTray() {
    if (!tray) return;
    const current = state.live && state.sharing ? state.mode==='control' ? '正在共享 · 允许控制' : '正在共享 · 仅查看' :
        state.connected ? '会话中' : state.invitation ? '等待连接' : state.standby ?
            status().unlocked ? '无人值守已开启' : '等待桌面解锁' : '工作台';
    tray.setToolTip('Foldreach · '+current);
    tray.setContextMenu(Menu.buildFromTemplate([
        {label:current,enabled:false},
        {label:'打开工作台',click:show},
        {label:state.sharing || state.invitation ? '停止共享' : '断开连接',enabled:!!(state.connected||state.invitation),click:()=>stop()},
        {label:'暂停无人值守',enabled:!!state.standby,click:()=>stop(true)},
        {type:'separator'},{label:'退出 Foldreach',click:()=>app.quit()}
    ]));
}
function interrupted() {
    viewers?.closeAll();
    saves?.clear();
    capture.end();
    nearby.close();
    network.shutdown();
    emit('background');
    updateTray();
}
function refresh() {
    if (quitting) return;
    if (!status().unlocked) interrupted();
    else {
        capture.sync();
        emit('refresh');
        updateTray();
    }
}
function setState(data) {
    const previous=state;
    state={connected:data.connected===true,standby:data.standby===true,sharing:data.sharing===true,
        live:data.live===true,stay:data.stay===true,mode:data.mode,invitation:data.invitation===true};
    if (!state.sharing) capture.end();
    if(!state.live && previous.live) saves.clear();
    if (state.sharing && !state.stay && !previous.sharing) show();
    if (state.sharing && state.live && !previous.live) {
        if (windows) win.setOverlayIcon(nativeImage.createFromPath(icon),'正在共享桌面');
        win.setTitle('正在共享 · Foldreach');
    } else if (!state.sharing) {
        if (windows) win.setOverlayIcon(null,'');
        win.setTitle('Foldreach');
    }
    updateTray();
}

async function handle(data) {
    switch (data.op) {
    case 'info':
        return {platform,host:true,addresses:addresses(),...status(),camera:false,windows:true,
            autostart:login.active(),updates:!!updater?.enabled,adapters:adapters(),
            protocols:availableProtocols(process.platform),
            discovery:true,wake:true};
    case 'launchProtocol':
        if (!status().unlocked) throw Error('permission');
        if (typeof data.protocol !== 'string' || !data.route || data.route.kind !== 'lan') throw Error('invalid');
        await probeNative({protocol:data.protocol,host:data.route.address,port:data.port});
        if (!status().unlocked) throw Error('permission');
        return launchNative({platform:process.platform,protocol:data.protocol,host:data.route.address,port:data.port});
    case 'discover':
        if(!status().unlocked) throw Error('permission');
        return nearby.browse(JSON.parse(book.read()).peers);
    case 'wake':
        if(!status().unlocked) throw Error('permission');
        return wake.request(JSON.parse(book.read()).peers.find(peer=>peer.key===data.key));
    case 'openWindow':return viewers.open(data.key);
    case 'autostart':return login.set(data.enabled);
    case 'checkUpdate':
    case 'downloadUpdate': {
        if(!updater?.enabled || updateJob) throw Error('busy');
        const job=updateJob=new AbortController();
        try {
            const current=offer;
            offer=undefined;
            if(data.op==='checkUpdate') {
                const candidate=await updater.check({signal:job.signal});
                if(!job.signal.aborted) offer=candidate;
                return candidate;
            }
            if(!current) throw Error('invalid');
            const verified=await updater.download(current,{signal:job.signal});
            if(!job.signal.aborted && !quitting) shell.showItemInFolder(verified);
        } finally { if(updateJob===job) updateJob=undefined; }
        return;
    }
    case 'saveStart':case 'saveChunk':case 'saveFinish':case 'saveCancel':
        return saves[data.op](data);
    case 'readBook': return book.read();
    case 'writeBook':
        book.write(data.book,data.previous);
        viewers.sync();
        return;
    case 'status': return setState(data);
    case 'open': case 'write': case 'close':return network[data.op](data);
    case 'unlisten':nearby.remove(data.listener);return network.unlisten(data);
    case 'listen':
        if(!status().unlocked || status().portal && !state.invitation) throw Error('permission');
        await network.listen(data);
        if(data.service && network.listeners.has(data.listener)) {
            nearby.announce(data.listener,data.address,data.service);
            network.listeners.get(data.listener).once('close',()=>nearby.remove(data.listener));
        }
        return;
    case 'accept':
        if (!status().unlocked) throw Error('permission');
        return network[data.op](data);
    case 'prepare': case 'capture': case 'activate': case 'input': case 'sound':
        if (!state.sharing || !state.connected || (data.control && state.mode!=='control')) throw Error('permission');
        return capture[data.op](data);
    case 'stop': return capture.stop(data);
    default: throw Error('invalid');
    }
}
async function request(event,text) {
    if (typeof text!=='string' || text.length>2200000) return;
    if (!mainFrame(event.senderFrame)) return viewers?.request(event,text);
    let data,token;
    try {
        data=JSON.parse(text);
        token=id(data.id);
        const value=await handle(data);
        if (mainFrame(event.senderFrame)) deliver({id:token,ok:true,value});
    } catch (error) {
        if (!token) return;
        const reason = ['readBook','writeBook'].includes(data.op) ? 'storage' :
            ['invalid','permission','busy','closed'].includes(error.message) ? error.message : 'unavailable';
        deliver({id:token,ok:false,reason});
    }
}

function createWindow() {
    const view=new BrowserWindow({
        width:1030,height:815,minWidth:375,minHeight:460,backgroundColor:'#f3f5fb',icon,title:'Foldreach',
        autoHideMenuBar:true,show:false,
        webPreferences:{
            preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,nodeIntegration:false,
            sandbox:true,webviewTag:false,webSecurity:true,devTools:false,backgroundThrottling:false,
            disableDialogs:true,spellcheck:false,autoplayPolicy:'no-user-gesture-required'
        }
    });
    view.removeMenu();
    return view;
}
function teardown() {
    capture.end();
    nearby.close();
    network.shutdown();
    saves.clear();
    viewers.closeAll();
    updateJob?.abort();
    offer=undefined;
}
async function start() {
    book=new BookStore(app.getPath('userData'),safeStorage);
    login=new LoginItem({platform:process.platform,app,path:process.execPath,config:app.getPath('appData')});
    saves=new SaveDialog(async name=>{
        const result=await dialog.showSaveDialog(win,{title:'保存到本机',defaultPath:name,
            buttonLabel:'保存为新文件',properties:['createDirectory','showOverwriteConfirmation','dontAddToRecent']});
        return result.canceled?null:result.filePath;
    });
    viewers=new ViewerWindows({create:createWindow,book,url,platform,status,
        connected:(key,route)=>emit('viewerConnected',{key,route}),
        visited:(key,visit)=>emit('visit',{key,visit})});
    try {
        updater=require('./update.cjs').createUpdater({...require('./update-config.json'),
            version:app.getVersion(),build:require('./package.json').build,directory:path.join(app.getPath('userData'),'updates')});
    } catch {updater=undefined;}
    network=new Network(emit);
    capture=new Capture({
        executable,display:()=>screen.getPrimaryDisplay(),status,
        displays:()=>{
            const primary=screen.getPrimaryDisplay();
            return [primary,...screen.getAllDisplays().filter(d=>d.id!==primary.id).sort((a,b)=>a.id-b.id)];
        },
        physical:d=>windows?screen.dipToScreenRect(null,d.bounds):
            Object.fromEntries(Object.entries(d.bounds).map(([name,value])=>[name,Math.round(value*d.scaleFactor)])),
        samples:(token,bytes)=>emit('audio:'+token,bytes),
        observe:process.platform==='linux'?change=>observeChanges(executable,change):undefined,
        activity:(token,idle)=>emit('activity:'+token,idle),
        sources:()=>desktopCapturer.getSources({types:['screen'],thumbnailSize:{width:0,height:0},fetchWindowIcons:false}),
        failed:ticket=>emit('desktop:'+ticket)
    });
    watcher=new Watcher(executable,refresh);
    protocol.handle('foldreach',async request=>{
        const resource=new URL(request.url);
        const name=resource.pathname.slice(1);
        if (request.method!=='GET' || resource.host!=='app' || !files.has(name)) return new Response(null,{status:404});
        const data=await fs.readFile(path.join(__dirname,'client',name));
        return new Response(data,{headers:{'Content-Type':files.get(name),'Cache-Control':'no-store','X-Content-Type-Options':'nosniff'}});
    });
    const trusted=session.defaultSession;
    trusted.setPermissionCheckHandler((contents,permission)=>contents===win?.webContents &&
        (permission==='clipboard-sanitized-write'|| permission==='display-capture' && capture.active?.stage==='requested'));
    trusted.setPermissionRequestHandler((contents,permission,reply)=>{
        reply(contents===win?.webContents && (permission==='clipboard-sanitized-write' ||
            permission==='display-capture' && capture.active?.stage==='requested'));
    });
    trusted.setDisplayMediaRequestHandler((request,reply)=>{
        try {
            if (!mainFrame(request.frame) || !request.videoRequested ||
                !!request.audioRequested!==!!capture.active?.loopback) return reply({});
            const source=capture.source();
            reply(request.audioRequested?{video:source,audio:'loopback'}:{video:source});
        } catch { reply({}); }
    });
    win=createWindow();
    win.webContents.setWindowOpenHandler(()=>({action:'deny'}));
    win.webContents.on('will-navigate',e=>e.preventDefault());
    win.webContents.on('will-attach-webview',e=>e.preventDefault());
    win.webContents.on('render-process-gone',(_event,details)=>{
        teardown();
        if(quitting) return;
        const recover=state.standby && login.active() && canRecover(details.reason,restarts);
        if(!recover) {app.quit();return;}
        restarts.push(Date.now());
        state={};
        win.setTitle('恢复工作台 · Foldreach');
        updateTray();
        show();
        setTimeout(()=>{if(!quitting) void win.loadURL(url).catch(()=>app.quit());},1800);
    });
    win.webContents.on('did-start-navigation',(_event,_target,_inPlace,top)=>{
        if (top) teardown();
    });
    ipcMain.on('foldreach:request',request);
    ipcMain.on('foldreach:paste',(event,invitation)=>{
        if(mainFrame(event.senderFrame) && win.isFocused() && status().unlocked &&
           (invitation ? !state.connected && !state.invitation : state.connected && state.live && state.mode==='control')) win.webContents.paste();
    });
    try {
        tray=new Tray(icon);
        tray.on('click',show);
        updateTray();
    } catch { tray=undefined; }
    win.on('close',event=>{
        if (quitting) return;
        if (tray && state.standby) {
            event.preventDefault();
            if (!state.stay && (state.connected || state.invitation)) stop();
            win.hide();
        } else app.quit();
    });
    app.on('before-quit',()=>{
        if (quitting) return;
        quitting=true;
        watcher.close();
        teardown();
        tray?.destroy();
    });
    powerMonitor.on('lock-screen',()=>{locked=true;interrupted();});
    powerMonitor.on('unlock-screen',()=>{locked=false;refresh();});
    powerMonitor.on('suspend',()=>{suspended=true;interrupted();});
    powerMonitor.on('resume',()=>{suspended=false;refresh();});
    for (const change of ['display-added','display-removed','display-metrics-changed']) {
        screen.on(change,()=>{ capture.fail(capture.active); refresh(); });
    }
    win.once('ready-to-show',show);
    await win.loadURL(url);
}
