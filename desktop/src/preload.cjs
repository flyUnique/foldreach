'use strict';
const {contextBridge,ipcRenderer} = require('electron');
// A real click can paste into the pairing field or transfer draft. The renderer has no general clipboard read permission.
document.addEventListener('click',event=>{
    if(!event.isTrusted || !document.hasFocus() || !(event.target instanceof Element)) return;
    const button=event.target.closest('button[data-paste-draft],button[data-paste-invitation]');
    if(!button || button.disabled) return;
    const invitation=button.hasAttribute('data-paste-invitation');
    const draft=invitation ? button.closest('.field')?.querySelector('input[data-invitation]') :
        button.closest('.transfer')?.querySelector('textarea[data-draft]');
    if(!(draft instanceof (invitation?HTMLInputElement:HTMLTextAreaElement))) return;
    event.preventDefault();
    draft.focus();
    draft.select();
    if(document.activeElement===draft) ipcRenderer.send('foldreach:paste',invitation);
},true);
let subscribed = false;
contextBridge.exposeInMainWorld('FoldreachNative',{
    postMessage(value) {
        if (typeof value === 'string' && value.length <= 2200000) ipcRenderer.send('foldreach:request',value);
    },
    subscribe(receive) {
        if (subscribed || typeof receive !== 'function') return;
        subscribed = true;
        ipcRenderer.on('foldreach:reply',(_event,value)=>receive(value));
    }
});
