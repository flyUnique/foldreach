'use strict';
const {chromium} = require('/playwright');
const assert = require('node:assert/strict');
const {setTimeout:delay} = require('node:timers/promises');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const {createInterface} = require('node:readline');
const button = (page,name) => page.getByRole('button',{name,exact:true});
const pages=[],faults=[];
const relay=!!process.env.FOLDREACH_QA_TOKEN;
const measurePages=process.env.FOLDREACH_VIDEO_TEST==='pages';
let stage='boot';
async function waitUntil(check,timeout=25000) {
    const deadline=Date.now()+timeout;
    while (Date.now()<deadline) {
        try { if (await check()) return; } catch {}
        await delay(120);
    }
    throw Error('timeout');
}
async function get(port) {
    const address='http://127.0.0.1:'+port;
    await waitUntil(async()=> (await fetch(address+'/json/version')).ok);
    const browser=await chromium.connectOverCDP(address);
    let page;
    await waitUntil(()=>!!(page=browser.contexts()[0]?.pages().find(p=>p.url().startsWith('foldreach://app/'))));
    pages.push(page);
    page.setDefaultTimeout(16500);
    page.on('pageerror',error=>faults.push(error.name));
    page.on('crash',()=>faults.push('renderer crash'));
    if (process.env.FOLDREACH_QA_TRACE) page.on('console',msg=>{
        if (/^qa:(?:[a-z ]+|[a-z/]+|[0-9]+)$/.test(msg.text())) console.log(Date.now()%100000,port,msg.text());
    });
    await page.locator('.id-number').waitFor();
    if (process.env.FOLDREACH_QA_TRACE) await page.evaluate(()=>{
        // Record only connection state names and numeric ICE error codes for this synthetic test.
        const states=window.qaState=[];
        const note=text=>console.debug('qa:'+text);
        const capture=navigator.mediaDevices.getDisplayMedia.bind(navigator.mediaDevices);
        navigator.mediaDevices.getDisplayMedia=async request=>{
            note('capture requested');
            const source=await capture(request);
            note('capture ready');
            return source;
        };
        const Native=window.RTCPeerConnection;
        window.RTCPeerConnection=class extends Native {
            constructor(...args) {
                super(...args);
                const events=[];
                states.push(events);
                const state=()=>{
                    const status=this.iceGatheringState+'/'+this.iceConnectionState+'/'+this.connectionState;
                    events.push(status);
                    note(status);
                };
                for (const name of ['icegatheringstatechange','iceconnectionstatechange','connectionstatechange']) {
                    this.addEventListener(name,state);
                }
                this.addEventListener('icecandidateerror',e=>{ events.push(e.errorCode); note(e.errorCode); });
            }
            createDataChannel(...args) {
                const channel=super.createDataChannel(...args);
                channel.addEventListener('open',()=>note('data open'));
                channel.addEventListener('close',()=>note('data close'));
                return channel;
            }
            close() { note('closing'); super.close(); note('closed'); }
        };
    });
    if(measurePages) await page.evaluate(()=>{
        const original=RTCPeerConnection.prototype.setRemoteDescription;
        RTCPeerConnection.prototype.setRemoteDescription=function(...args) {
            window.qaPeer=this;
            return original.apply(this,args);
        };
    });
    return page;
}

async function input(viewer,system) {
    let device;
    const flags = new Set();
    if (system === 'Windows') {
        fs.writeFileSync('/signals/test-window','');
        await waitUntil(()=>fs.existsSync('/signals/ready'),9000);
    } else {
        device=spawn('stdbuf',['-oL','xev','-display',':95','-event','mouse','-event','keyboard','-geometry','430x380+340+230'],
            {stdio:['ignore','pipe','ignore']});
        createInterface({input:device.stdout}).on('line',line=>{
            const event = /^(KeyPress|KeyRelease|ButtonPress|ButtonRelease) event/.exec(line);
            if (event) flags.add(event[1]);
        });
    }
    try {
        await delay(540);
        await viewer.locator('.view video').click();
        await viewer.keyboard.press('a');
        await waitUntil(()=>system==='Windows' ? fs.existsSync('/signals/observed') : flags.size===4,14000);
        console.log('PASS',system,'synthetic test window received both mouse and keyboard press/release');
    } finally { device?.kill(); }
}

async function session(host,viewer,system) {
    stage = system+' invite';
    await host.getByText('开启邀请，核对后决定对方能否控制。',{exact:true}).waitFor();
    await button(host,'开启邀请').click();
    if (relay) {
        await button(host,'跨网').click();
        await host.getByLabel('允许通过设备 ID 连接').check();
        await host.getByLabel('协调服务域名').fill('desk.example.org');
        await host.getByLabel('服务访问密钥').fill(process.env.FOLDREACH_QA_TOKEN);
    }
    await button(host.getByRole('dialog'),'开启邀请').click();
    const invitation = relay ? await host.locator('[data-device-id]').innerText() : await host.getByLabel('本次配对码').inputValue();
    await viewer.getByLabel('设备 ID 或配对码',{exact:true}).fill(invitation);
    if (relay) await viewer.getByLabel('协调服务域名').fill('desk.example.org');
    await button(viewer,'请求控制').click();
    await button(viewer,'连接').click();
    stage = system+' approve';
    assert.ok((await viewer.locator('.verify').textContent())===(await host.locator('.verify').textContent()));
    await button(viewer,'校验码一致，确认连接').click();
    await host.getByRole('checkbox').check();
    await button(host,'允许控制').click();
    const live = async () => {
        const operation=stage;
        stage=operation+' starting desktop';
        await host.getByRole('heading',{name:'正在共享桌面'}).waitFor();
        stage=operation+' first frame';
        await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
        stage=operation+' path';
        await viewer.getByText(relay ? '中继' : '直连',{exact:true}).waitFor();
    };
    stage = system+' video';
    await live();
    await button(viewer,'键盘').waitFor();
    console.log('PASS',system,'as host, grant and video on the other desktop',relay ? 'via forced TURN' : 'via LAN');
    if(measurePages) {
        stage=system+' fast motion and synthetic pages';
        await require('./windows-pages.cjs').measure(viewer,system,relay,waitUntil);
        await button(host,'停止并暂停无人值守').click();
        await host.getByText('无人值守已暂停',{exact:true}).waitFor();
        await viewer.locator('.id-number').waitFor();
        return;
    }
    await button(viewer,'断开').click();
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    stage = system+' view-only resume';
    await button(viewer,'已配对设备').click();
    if (relay) await viewer.getByText('在线',{exact:true}).waitFor();
    await button(viewer.getByRole('region',{name:'已连接主机'}),'仅查看').click();
    await live();
    assert.equal(await button(viewer,'键盘').count(),0);
    await button(host,'停止共享').click();
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await button(viewer,'工作台').click();
    await viewer.locator('.id-number').waitFor();
    stage = system+' control resume';
    await button(viewer,'控制').click();
    await live();
    await button(viewer,'键盘').waitFor();
    stage = system+' input';
    await exerciseInput(host,viewer,system);
}

async function exerciseInput(host,viewer,system) {
    await input(viewer,system);
    await button(host,'停止并暂停无人值守').click();
    await host.getByText('无人值守已暂停',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    console.log('PASS',system,'saved view and control, stop and pause');
}

async function reversed(host,viewer,system) {
    stage=system+' reversed authorization';
    await require('./reverse.cjs').reverse(host,viewer,relay);
    stage=system+' reversed input';
    await exerciseInput(host,viewer,system);
}

async function run() {
    const [win,linux]=await Promise.all([get(9481),get(9482)]);
    await win.getByText('Windows · 0.5.2',{exact:true}).waitFor();
    await linux.getByText('Linux · 0.5.2',{exact:true}).waitFor();
    console.log('PASS both native windows and device identities');
    if (process.env.FOLDREACH_WINDOWS_FIRST) {
        await session(win,linux,'Windows');
        if(!measurePages) await reversed(linux,win,'Linux');
    } else {
        await session(linux,win,'Linux');
        if(!measurePages) await reversed(win,linux,'Windows');
    }
    assert.deepEqual(faults,[]);
    fs.writeFileSync('/signals/stop','');
}
run().then(()=>process.exit(0),async error=>{
    console.error('Stage failed',stage,error.name,faults);
    for (const page of pages) {
        if (page.isClosed()) continue;
        const query=page.evaluate(()=>({
            visible:Array.from(document.querySelectorAll('h1,h2,.notice,.platform,.host-entry p'),e=>e.textContent),
            state:window.qaState?.at(-1)
        }));
        console.error(await Promise.race([query.catch(()=>null),delay(1200,'Renderer did not respond')]));
    }
    process.exit(1);
});
