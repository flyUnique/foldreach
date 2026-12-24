'use strict';

const {Network,id}=require('./network.cjs');
const {viewerState}=require('./settings.cjs');

// These windows can only view the peer chosen in the main window. They have no listener,
// native input, media source, book mutation, file-save or system integration capabilities.
class ViewerWindows {
    constructor({create,book,url,platform,status,connected,visited}) {
        Object.assign(this,{create,book,url,platform,status,connected,visited});
        this.active=new Map();
    }
    closeAll() {
        for(const {win} of [...this.active.values()]) win.destroy();
    }
    sync() {
        if(!this.active.size) return;
        let book;
        try { book=JSON.parse(this.book.read()); } catch { this.closeAll();return; }
        for(const unit of this.active.values()) {
            try {
                const state=viewerState(book,unit.key);
                if(state.seed===unit.record.seed && JSON.stringify(state.peers)===JSON.stringify(unit.record.peers)) continue;
            } catch { /* This device was removed. */ }
            unit.win.destroy();
        }
    }
    async open(key) {
        if(!this.status().unlocked) throw Error('permission');
        if(this.active.has(key)) {
            const existing=this.active.get(key).win;
            if(existing.isMinimized()) existing.restore();
            existing.show();
            existing.focus();
            return;
        }
        if(this.active.size>=5) throw Error('busy');
        const record=viewerState(JSON.parse(this.book.read()),key);
        const win=this.create();
        const sender=win.webContents;
        const route=record.peers[0].route;
        const deliver=data=>{
            if(!sender.isDestroyed() && sender.getURL()===this.url)
                sender.send('foldreach:reply',Buffer.from(JSON.stringify(data)).toString('base64'));
        };
        const network=new Network((topic,value)=>deliver({topic,value}));
        const unit={win,network,record,key,deliver,sender,route};
        this.active.set(key,unit);
        win.setTitle('仅查看 · Foldreach');
        win.on('page-title-updated',event=>event.preventDefault());
        win.on('closed',()=>{this.active.delete(key);network.shutdown();});
        sender.on('render-process-gone',()=>win.destroy());
        sender.on('will-navigate',event=>event.preventDefault());
        sender.on('did-start-navigation',()=>network.shutdown());
        sender.on('will-attach-webview',event=>event.preventDefault());
        sender.setWindowOpenHandler(()=>({action:'deny'}));
        win.once('ready-to-show',()=>win.show());
        try {await win.loadURL(this.url);}
        catch(error) {if(!win.isDestroyed()) win.destroy();throw error;}
    }
    async dispatch(unit,data) {
        if(!this.status().unlocked || this.active.get(unit.key)!==unit) throw Error('permission');
        const {record,network,route}=unit;
        switch(data.op) {
        case 'info':return {auxiliary:true,platform:this.platform,addresses:[],host:false,
            unlocked:true,canControl:false,camera:false};
        case 'readBook':return JSON.stringify(record);
        case 'open':
            if(data.route?.address!==route.address || data.route.kind!==route.kind) throw Error('permission');
            return network.open({socket:data.socket,route});
        case 'write':case 'close':return network[data.op](data);
        case 'viewerConnected':
            this.connected(unit.key,route);return;
        case 'visit':
            if(!data.visit || data.visit.hosting!==false || data.visit.mode!=='view') throw Error('invalid');
            this.visited(unit.key,data.visit);return;
        default:throw Error('permission');
        }
    }
    async request(event,text) {
        const unit=Array.from(this.active.values()).find(v=>v.sender===event.sender);
        if(!unit || event.senderFrame!==unit.sender.mainFrame || unit.sender.getURL()!==this.url) return;
        let token;
        try {
            const data=JSON.parse(text);
            token=id(data.id);
            const value=await this.dispatch(unit,data);
            if(event.senderFrame===unit.sender.mainFrame) unit.deliver({id:token,ok:true,value});
        } catch {
            if(token) unit.deliver({id:token,ok:false,reason:'unavailable'});
        }
    }
}
module.exports={ViewerWindows};
