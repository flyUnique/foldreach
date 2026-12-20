'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {EventEmitter}=require('node:events');
const {selectWorkbench,runFixture}=require('../../scripts/qa/windows-video.cjs');

function target(port) {
    return {type:'page',url:'foldreach://app/index.html',webSocketDebuggerUrl:
        `ws://127.0.0.1:${port}/devtools/page/0123456789ABCDEF0123456789ABCDEF`};
}

test('the Windows synthetic fixture only selects its own package on the assigned loopback port',()=>{
    const page=target(47100);
    assert.equal(selectWorkbench([page],47100),page.webSocketDebuggerUrl);
    assert.equal(selectWorkbench([page],47101),undefined);
    assert.equal(selectWorkbench([page,page],47100),undefined);
    for(const entry of [
        {...page,type:'worker'},{...page,url:'https://example.invalid/'},
        {...page,webSocketDebuggerUrl:page.webSocketDebuggerUrl.replace('127.0.0.1','localhost.invalid')},
        {...page,webSocketDebuggerUrl:page.webSocketDebuggerUrl+'/other'}
    ]) assert.equal(selectWorkbench([entry],47100),undefined);
});

class Socket extends EventEmitter {
    addEventListener(event,fn){ this.on(event,fn); }
    send(text){
        const {id,method,params}=JSON.parse(text);
        assert.equal(method,'Runtime.evaluate');
        assert.ok(params.awaitPromise && params.returnByValue);
        assert.match(params.expression,/captureStream/);
        assert.doesNotMatch(params.expression,/getDisplayMedia|getUserMedia|localStorage|sessionStorage|clipboard/);
        this.id=id;
    }
    close(){ this.closed=true; }
    result(value){
        this.emit('message',{data:JSON.stringify({id:this.id,result:{result:{value}}})});
    }
}

test('native media smoke accepts three complete synthetic runs and discards extra payloads',async()=>{
    const socket=new Socket();
    const promise=runFixture(socket,500);
    socket.emit('open');
    const result={sent:[45,39,21],decoded:[30,32,20],codecs:['VP8','H264','AV1']};
    socket.result({...result,extra:'discard'});
    assert.deepEqual(await promise,result);
    assert.equal(socket.closed,true);
});

test('renderer loss, invalid results, JS exception and timeout fail without logging page content',async()=>{
    for(const [mode,code] of [['crash','renderer'],['close','closed'],['old','incomplete'],['invalid','incomplete'],['codec','incomplete'],['ice','ice'],['channel','transport'],['hidden','incomplete'],['render','render'],['error','exception'],['timeout','timeout']]){
        const socket=new Socket();
        const task=runFixture(socket,mode==='timeout'?15:500);
        socket.emit('open');
        if(mode==='ice') socket.result({failed:'ice'});
        if(mode==='channel') socket.result({failed:'transport'});
        if(mode==='render') socket.result({failed:'render'});
        if(mode==='hidden') socket.result({failed:'do not disclose details'});
        if(mode==='old') socket.result({sent:[25,22],decoded:[21,19],codecs:['VP8','H264']});
        if(mode==='invalid') socket.result({sent:[25,22,21],decoded:[21,0,19],codecs:['H264','H264','AV1']});
        if(mode==='codec') socket.result({sent:[25,22,24],decoded:[21,20,18],codecs:['VP8','H264','arbitrary detail']});
        if(mode==='crash') socket.emit('message',{data:JSON.stringify({method:'Inspector.targetCrashed'})});
        if(mode==='error') socket.emit('message',{data:JSON.stringify({id:socket.id,result:{exceptionDetails:{text:'private diagnostics'}}})});
        if(mode==='close') socket.emit('close');
        await assert.rejects(task,err=>err.message===code);
        assert.equal(socket.closed,true);
    }
});
