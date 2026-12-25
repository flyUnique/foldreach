import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { chromium } from 'playwright-core';
import { getDiffieHellman, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { mkdir } from 'node:fs/promises';
import net from 'node:net';
import tls from 'node:tls';
import { readFileSync } from 'node:fs';
import { X509Certificate } from 'node:crypto';

import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

import { launch, button, shell } from './support.mjs';

const root = path.resolve(import.meta.dirname,'../..');
const ca = process.env.FOLDREACH_TEST_CERT;
const directID = ca && process.env.FOLDREACH_ID_DIRECT === '1';
const android = process.env.FOLDREACH_ANDROID === '1';
const wechat = process.env.FOLDREACH_CLIENT === 'wechat';
const harmony = process.env.FOLDREACH_CLIENT === 'harmonyos';
const mobile = harmony || wechat;
const viewerCodec = process.env.FOLDREACH_TEST_VIDEO_CODEC;
if (viewerCodec) assert.ok(ca && !android && !mobile && ['AV1','H264','VP8'].includes(viewerCodec));
const legacyAudio = process.env.FOLDREACH_TEST_PCM==='1';
assert.ok(!android || !mobile);
const androidId = ca ? 'org.foldreach.controller.relayqa' : 'org.foldreach.controller';
const adb = (...args) => execFileSync('adb',['-s',process.env.ANDROID_SERIAL,...args],{encoding:'utf8'}).trim();
if (android && (!/^emulator-\d+$/.test(process.env.ANDROID_SERIAL) ||
    adb('emu','avd','name').split(/\r?\n/)[0] !== 'FoldreachQA')) throw Error('Expected a dedicated FoldreachQA emulator');
let forward;
async function androidView() {
    const pid=adb('shell','pidof',androidId);
    forward=adb('forward','tcp:0','localabstract:webview_devtools_remote_'+pid);
    const endpoint='http://127.0.0.1:'+forward;
    await waitUntil(async()=> {
        try { return (await fetch(endpoint+'/json/version')).ok; } catch { return false; }
    });
    const browser=await chromium.connectOverCDP(endpoint);
    let page;
    await waitUntil(()=>!!(page=browser.contexts()[0]?.pages().find(p=>p.url()==='https://appassets.androidplatform.net/index.html')));
    return {browser,page};
}
const sockets = new Set();
const server = net.createServer(socket => {
    if (!target || ca) { socket.destroy(); return; }
    const backend = net.connect(target,'127.0.0.1');
    for (const stream of [socket,backend]) {
        sockets.add(stream);
        stream.on('close',() => sockets.delete(stream));
        stream.on('error',() => { socket.destroy(); backend.destroy(); });
    }
    socket.pipe(backend).pipe(socket);
});
server.listen(android && !ca ? 46172 : 0,'127.0.0.1');
await once(server,'listening');
const gatewayPath = path.join(root,'.build/cross/gateway-test');
await mkdir(path.dirname(gatewayPath),{recursive:true});
execFileSync('go',['test','-c','-o',gatewayPath,'./internal/gateway'],{cwd:path.join(root,'native')});
const gateway = spawn(gatewayPath,['-test.run=^TestBrowserInterop$'],{env:{
    ...process.env,FOLDREACH_GATEWAY_TEST_PORT:String(server.address().port),
    FOLDREACH_GATEWAY_TEST_SITE:path.join(root,'web/build')
}});
const url = await new Promise((resolve,reject) => {
    gateway.stdout.on('data',chunk => {
        const match = chunk.toString().match(/FIXTURE (http:\/\/127\.0\.0\.1:\d+)/);
        if (match) resolve(match[1]);
    });
    gateway.once('exit',() => reject(Error('Cannot start gateway test')));
});
process.on('exit',()=>gateway.kill());
const browser = android ? null : await launch();
let stage = 'launch', target, done = false;
const issues = [];
let {page}=android ? await androidView() : {page:await browser.newPage({locale:'zh-CN',
    ...(mobile ? {viewport:{width:390,height:828},isMobile:true,hasTouch:true} : {viewport:{width:1100,height:750}})})};
const native = harmony ? await (await import('./harmony-shell.mjs')).harmonyShell(page,()=>target,ca) : undefined;
const clientURL = native?.url || url+(wechat?'/?client=wechat':'');
function observe(tab) {
    tab.setDefaultTimeout(11000);
    tab.on('pageerror',err => issues.push([stage,err.name,err.stack?.split('\n').slice(1,5).map(s=>s.slice(-90))]));
    tab.on('console',msg => { if (msg.type() === 'error') issues.push('console'); });
    tab.on('crash',()=>issues.push('crash'));
}
observe(page);
function mapTURN({address,directID}) {
    // The ephemeral coturn container runs only on the test runner's loopback interface.
    const Peer = window.RTCPeerConnection;
    window.RTCPeerConnection = class extends Peer {
        constructor(options) {
            if (options.iceTransportPolicy !== (directID ? 'all' : 'relay')) throw Error('Unexpected ICE policy');
            for (const server of options.iceServers) {
                server.urls = [server.urls].flat().map(url => url.replace('turn.example.org',address));
            }
            super(options);
        }
    };
}
if (ca) {
    if (android) await page.evaluate(mapTURN,{address:'10.0.2.2',directID});
    else await page.addInitScript(mapTURN,{address:'127.0.0.1',directID});
}
// Constrain the synthetic receiver only. Check the decoded stream so a
// preferred offer or a codec capability alone cannot count as interop.
if (viewerCodec) await page.addInitScript(codec => {
    const Peer = window.RTCPeerConnection;
    const create = Peer.prototype.createAnswer;
    Peer.prototype.createAnswer = function(options) {
        const video = this.getTransceivers().find(t => t.receiver.track.kind === 'video');
        const supported = RTCRtpReceiver.getCapabilities('video').codecs;
        const choices = supported.filter(c => c.mimeType.toUpperCase() === 'VIDEO/' + codec);
        if (!video || !choices.length) throw new Error('Missing test receiver codec');
        video.setCodecPreferences(choices);
        window.testReceiver = video.receiver;
        return create.call(this, options);
    };
}, viewerCodec);
if (!android) await page.goto(clientURL);
await page.locator('.id-number').waitFor();

function write(socket,data) {
    const header = Buffer.alloc(4);
    header.writeUInt32BE(data.length);
    socket.write(Buffer.concat([header,data]));
}
function frames(socket,handler) {
    let buffer = Buffer.alloc(0);
    let chain = Promise.resolve();
    socket.on('data',chunk => {
        buffer = Buffer.concat([buffer,chunk]);
        while (buffer.length >= 4) {
            const n = buffer.readUInt32BE(0);
            if (n === 0 || n > 262144) { socket.destroy(); return; }
            if (buffer.length < n+4) break;
            const frame = buffer.subarray(4,n+4);
            buffer = buffer.subarray(n+4);
            chain = chain.then(() => handler(frame)).catch(error => {
                console.error('Failed at',stage,error.name);
                issues.push(stage);
                socket.destroy();
            });
        }
    });
    socket.on('error',()=>{});
}

let host,port,inputs = 0,captures = 0,audioTimer;
const active = new Map(),listeners = new Map();
const tone=Buffer.alloc(640);
for(let i=0;i<320;i++) tone.writeInt16LE(Math.round(10000*Math.sin(i*Math.PI/20)),i*2);
async function share() {
    host = await browser.newPage({locale:'zh-CN'});
    observe(host);
    const emit = (topic,value) => host.evaluate(msg => window.foldreachReceive(msg),Buffer.from(JSON.stringify({topic,value})).toString('base64'));
    await shell(host,async command => {
        const {op,socket,listener} = command;
        switch (op) {
        case 'open': {
            assert.ok(ca);
            assert.deepEqual(command.route,{kind:'mesh',address:'desk.example.org'});
            const client = tls.connect({host:'127.0.0.1',port:46173,servername:command.route.address,
                minVersion:'TLSv1.3',ca:new X509Certificate(readFileSync(ca)).toString()});
            await once(client,'secureConnect');
            active.set(socket,client);
            frames(client,data => emit('wire:'+socket,data.toString('base64')));
            client.on('close',() => { active.delete(socket); void emit('wire:'+socket,null).catch(()=>{}); });
            return;
        }
        case 'listen': {
            const service = net.createServer({pauseOnConnect:true},client => {
                const id = randomBytes(16).toString('hex');
                active.set(id,client);
                frames(client,data => emit('wire:'+id,data.toString('base64')));
                client.on('close',() => { active.delete(id); void emit('wire:'+id,null).catch(()=>{}); });
                void emit('listen:'+listener,id);
            });
            listeners.set(listener,service);
            service.listen(0,'127.0.0.1');
            await once(service,'listening');
            port = service.address().port;
            return;
        }
        case 'unlisten': listeners.get(listener)?.close(); listeners.delete(listener); return;
        case 'accept': active.get(socket).resume(); return;
        case 'close': active.get(socket)?.end(); return;
        case 'write': write(active.get(socket),Buffer.from(command.data,'base64')); return;
        case 'prepare': return {width:640,height:command.index===1?800:360,count:command.displays?2:1};
        case 'sound':
            clearInterval(audioTimer);
            if(command.enabled) audioTimer=setInterval(()=>{
                void emit('audio:'+command.session,tone.toString('base64')).catch(()=>{});
            },20);
            return;
        case 'capture': captures++; return;
        case 'activate': return;
        case 'input': inputs++; return;
        case 'stop': return;
        default: throw Error('Unknown operation');
        }
    });
    await host.addInitScript(legacy=>{
        if(legacy) Object.defineProperty(globalThis,'AudioEncoder',{value:undefined});
        const send=RTCDataChannel.prototype.send;
        window.opusBlocks=0;
        RTCDataChannel.prototype.send=function(bytes) {
            if(bytes[0]===3) window.opusBlocks++;
            return send.call(this,bytes);
        };
    },legacyAudio);
    await host.addInitScript(() => {
        navigator.mediaDevices.getDisplayMedia = async () => {
            const canvas = document.createElement('canvas');
            canvas.width = 640; canvas.height = 360;
            const ctx = canvas.getContext('2d');
            const stream = canvas.captureStream(24);
            let i = 0;
            const interval = setInterval(() => {
                if (!stream.active) { clearInterval(interval); return; }
                ctx.fillStyle = ++i % 2 ? '#327595' : '#36789a';
                ctx.fillRect(0,0,640,360);
            },42);
            return stream;
        };
    });
    if (ca) await host.addInitScript(mapTURN,{address:'127.0.0.1',directID});
    await host.goto(url);
    await button(host,'开启邀请').click();
    if (ca) {
        await button(host,'跨网').click();
        await host.getByLabel('允许通过设备 ID 连接').check();
        await host.getByLabel('协调服务域名').fill('desk.example.org');
        await host.getByLabel('服务访问密钥').fill(process.env.HOST_TOKEN);
    }
    await button(host.getByRole('dialog'),'开启邀请').click();
    if (ca) return {step:'ready',value:await host.locator('[data-device-id]').innerText()};
    return {step:'ready',port:await host.getByLabel('本次配对码').waitFor().then(()=>port),
        value:await host.getByLabel('本次配对码').inputValue()};
}

async function waitUntil(condition) {
    for (let i=0; i<200; i++) {
        if (await condition()) return;
        await delay(35);
    }
    throw Error('Timeout');
}
async function handle({step,port:next,value}) {
    stage = step;
    if (next) target = next;
    console.log('Checking',step);
    switch (step) {
    case 'deviceID':
    case 'invite':
        if (step === 'deviceID') {
            assert.match(value,/^[A-F0-9]{10}$/);
            await page.getByLabel('设备 ID 或配对码',{exact:true}).fill(value);
            await page.getByLabel('协调服务域名').fill('desk.example.org');
        } else if (harmony) {
            native.scan(value);
            await button(page,'扫码或选图').click();
            await page.locator('.pair-target').waitFor();
        } else await page.getByLabel('设备 ID 或配对码',{exact:true}).fill(value);
        await button(page,'请求控制').click();
        await button(page,'连接').click();
        break;
    case 'verify':
        assert.ok((await page.locator('.verify').textContent()).replaceAll(' ','') === value);
        await button(page,'校验码一致，确认连接').click();
        break;
    case 'control':
    case 'view': {
        await page.waitForFunction(() => document.querySelector('video')?.videoWidth === 640);
        if (viewerCodec) {
            await page.waitForFunction(async codec => {
                const stats = await window.testReceiver.getStats();
                for (const stream of stats.values()) {
                    if (stream.type === 'inbound-rtp' && stream.framesDecoded > 0 &&
                        stats.get(stream.codecId)?.mimeType.toUpperCase() === 'VIDEO/' + codec) return true;
                }
                return false;
            }, viewerCodec);
            console.log('PASS negotiated receiver decoded', viewerCodec);
        }
        const video = page.locator('.view video');
        if (mobile) await video.tap();
        else await video.click();
        await page.keyboard.press('a');
        assert.equal(await button(page,'键盘').count(),step === 'control' ? 1 : 0);
        await page.getByText(ca && !directID ? '中继' : '直连',{exact:true}).waitFor();
        return {step:'played'};
    }
    case 'viewerTools': {
        await button(page,'会话工具').click();
        const tools=page.getByRole('dialog',{name:'会话工具'});
        stage='file offer';
        await tools.getByText(/互通测试.bin/).waitFor();
        stage='accept received file';
        await button(tools,'接收').click();
        await tools.getByText('已接收并校验',{exact:true}).waitFor();
        if(harmony) {
            stage='simulated document save';
            await button(tools,'另存为').click();
            await tools.getByText('已提交保存请求，请检查文件位置。').waitFor();
            native.verifySave();
            console.log('PASS HAP bridge writes verified data to the simulated system picker destination');
        } else await button(tools,'丢弃').click();
        stage='choose profile';
        await tools.getByLabel('画质',{exact:true}).selectOption('smooth');
        stage='switch monitor';
        await tools.getByLabel('显示器',{exact:true}).selectOption('1');
        stage='request audio';
        await page.evaluate(legacy=>{
            if(legacy) Object.defineProperty(globalThis,'AudioDecoder',{value:undefined});
            window.audibleBlocks=0;
            window.opusBlocks=0;
            if(typeof AudioDecoder==='function') {
                const decode=AudioDecoder.prototype.decode;
                AudioDecoder.prototype.decode=function(chunk) {
                    window.opusBlocks++;
                    return decode.call(this,chunk);
                };
            }
            const start=AudioBufferSourceNode.prototype.start;
            AudioBufferSourceNode.prototype.start=function(...args) {
                if(this.buffer?.getChannelData(0).some(x=>Math.abs(x)>.03)) window.audibleBlocks++;
                return start.apply(this,args);
            };
        },legacyAudio);
        await button(tools,'播放系统声音').click();
        await button(tools,'关闭系统声音').waitFor();
        await page.waitForFunction(()=>window.audibleBlocks>=3);
        if(!android) assert.equal(await page.evaluate(()=>window.opusBlocks>=3),!legacyAudio);
        stage='stop audio';
        await button(tools,'关闭系统声音').click();
        await button(tools,'播放系统声音').waitFor();
        stage='return text';
        await tools.getByLabel('要发送的文本').fill('临时测试文本');
        stage='send text';
        await button(tools,'发送文本').click();
        stage='receipt';
        await tools.getByText('已送达',{exact:true}).waitFor();
        assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth));
        assert.ok(await tools.evaluate(element=>element.scrollWidth<=element.clientWidth+1));
        await button(tools,'关闭').click();
        stage='tools checked';
        console.log('PASS Apple host, explicit file receipt, text return, monitor switch, quality, output audio');
        return {step:'toolsChecked'};
    }
    case 'sharingTools': {
        await button(host,'会话工具').click();
        const tools=host.getByRole('dialog',{name:'会话工具'});
        await button(tools,'接收').click();
        await tools.getByText('已接收并校验',{exact:true}).waitFor();
        assert.ok(await tools.getByLabel('收到的文本').inputValue()==='临时测试文本');
        await button(tools,'丢弃').click();
        await tools.getByLabel('发送文件').setInputFiles({name:'virtual.bin',mimeType:'application/octet-stream',buffer:Buffer.alloc(302006,42)});
        await tools.getByText('已送达',{exact:true}).waitFor();
        await button(tools,'关闭').click();
        assert.equal(await host.evaluate(()=>window.opusBlocks>=3),!legacyAudio);
        console.log('PASS Apple viewer, simulated host monitor and audio, clipboard text and file data');
        return {step:'toolsChecked'};
    }
    case 'background':
        if (wechat) await page.goto('about:blank');
        else if (harmony) native.foreground(false);
        else adb('shell','input','keyevent','KEYCODE_HOME');
        break;
    case 'resumeView':
    case 'resumeLocked':
        if (android && step==='resumeView') {
            adb('forward','--remove','tcp:'+forward);
            adb('shell','am','force-stop',androidId);
            adb('shell','am','start','-W',androidId+'/.MainActivity');
            await delay(550);
            page=(await androidView()).page;
            observe(page);
        } else if (wechat && step === 'resumeView') await page.goto(clientURL);
        else {
            native?.foreground(true);
            if (step==='resumeLocked') await button(page,'工作台').click();
            await page.locator('.id-number').waitFor();
            await page.reload();
        }
        await page.locator('.id-number').waitFor();
        if (step === 'resumeView') {
            await button(page,'已配对设备').click();
            const recent=page.getByRole('region',{name:'已连接主机'});
            await button(recent,'仅查看').click();
        } else await button(page,'控制').first().click();
        break;
    case 'challenge': {
        const group = getDiffieHellman('modp14');
        const publicData = Buffer.concat([group.getPrime(),group.generateKeys()]);
        return {step:'public',value:publicData.toString('base64')};
    }
    case 'login':
        await page.getByPlaceholder('输入 Mac 登录密码').waitFor();
        assert.equal(await page.locator('.view video').count(),0);
        await button(page,'登录').click();
        await page.getByRole('alert').waitFor();
        // Random non-accounts, generated in the controller, never logged or stored.
        await page.evaluate(() => {
            for (const field of document.querySelectorAll('section label input')) {
                field.value = crypto.randomUUID().replaceAll('-','');
            }
        });
        await button(page,'登录').click();
        return {step:'submitted'};
    case 'loginDisplay':
        await page.waitForFunction(() => {
            const canvas = document.querySelector('.mac-display canvas');
            return canvas?.width === 128 && canvas.height === 80 &&
                canvas.getContext('2d').getImageData(1,1,1,1).data[0] === 0x65;
        });
        assert.equal(await page.locator('.view video, input[type=password]').count(),0);
        await button(page,'键盘').click();
        await button(page,'回车').click();
        return {step:'displayed'};
    case 'revoked':
        await page.locator('.id-number').waitFor();
        break;
    case 'share': return share();
    case 'approve':
        assert.ok((await host.locator('.verify').textContent()).replaceAll(' ','') === value);
        await host.getByLabel('授权这台设备无人值守').check();
        await host.locator('details.options summary').click();
        await host.getByLabel('允许切换至其他显示器').check();
        await host.getByLabel('允许播放本机系统声音').check();
        assert.equal(captures,0);
        await button(host,'允许控制').click();
        break;
    case 'stopHost':
        await waitUntil(() => inputs === 2);
        await button(host,'停止共享').click();
        await host.getByText('无人值守在线',{exact:true}).waitFor();
        return {step:'ready',port};
    case 'pauseHost':
        await waitUntil(() => inputs === 4 && captures === 3);
        await button(host,'停止并暂停无人值守').click();
        await host.getByText('无人值守已暂停',{exact:true}).waitFor();
        break;
    case 'done': done = true; break;
    default: throw Error('Unexpected stage');
    }
}

const runner = net.createServer(socket => {
    runner.close();
    frames(socket,async data => {
        const response = await handle(JSON.parse(data));
        if (response) write(socket,Buffer.from(JSON.stringify(response)));
    });
});
runner.listen(0,'127.0.0.1');
await once(runner,'listening');
const test = spawn('swift',['test','--filter','crossClientWebRTC'],{cwd:root,env:{
    ...process.env,FOLDREACH_CROSS_PORT:String(runner.address().port)
}});
let diagnostic = '';
for (const io of [test.stdout,test.stderr]) io.on('data',b => { diagnostic += b.toString(); });
const timer = setTimeout(() => test.kill('SIGTERM'),130000);
try {
    const [code] = await once(test,'exit');
    await delay(350);
    if (code !== 0 || !done || issues.length) {
        console.error('Stage',stage,'issues',issues);
        console.error(diagnostic.split('\n').filter(line => /error:|failed|Issue|recorded|✘/.test(line)).map(line=>line.slice(0,200)).slice(-10).join('\n'));
        for (const tab of [page,host].filter(Boolean)) {
            if (tab.isClosed()) continue;
            const text = await tab.evaluate(() => Array.from(document.querySelectorAll('h1,h2,[role=alert]'),el=>el.textContent));
            console.error('Screen',text);
        }
        throw Error('Cross platform exercise failed');
    }
    console.log('PASS',android ? 'Android APK' : wechat ? 'WeChat web client in mobile Chrome' :
        harmony ? 'HAP assets + ArkTS bridge with simulated system kits' : 'Chrome',
        directID ? 'to Swift via ID and direct WebRTC' : ca ? 'to Swift over TURN' : 'to Swift, saved access, synthetic lock display, handoff and revoke.');
} finally {
    clearTimeout(timer);
    clearInterval(audioTimer);
    native?.close();
    for (const socket of [...sockets,...active.values()]) socket.destroy();
    for (const listener of listeners.values()) listener.close();
    if (android) adb('forward','--remove','tcp:'+forward);
    else await browser.close();
    gateway.stdin.end();
    await once(gateway,'exit');
    server.close();
    if (runner.listening) runner.close();
}

if (android) process.exit(0);
