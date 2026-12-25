'use strict';
const {chromium} = require('/playwright');
const assert = require('node:assert/strict');
const {setTimeout:delay} = require('node:timers/promises');
const {spawn,execFileSync} = require('node:child_process');
const fs = require('node:fs');
const {createInterface} = require('node:readline');
const button = (page,name) => page.getByRole('button',{name,exact:true});
const browsers=[],pages=[],faults=[];
const extensions=require('./tools.cjs');
const resources=process.env.FOLDREACH_RESOURCE_TEST==='1'?require('./resources.cjs'):null;
const relay = !!process.env.FOLDREACH_QA_TOKEN;
let stage='boot', device;
async function waitUntil(check,timeout=14000) {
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
    browsers.push(browser);
    let page;
    await waitUntil(()=>!!(page=browser.contexts()[0]?.pages().find(p=>p.url().startsWith('foldreach://app/'))));
    pages.push(page);
    page.setDefaultTimeout(12000);
    page.on('pageerror',error=>faults.push(error.name));
    page.on('crash',()=>faults.push('renderer crash'));
    await page.locator('.id-number').waitFor();
    return page;
}

// Restart only this fixture's own Electron process. Reuse the home directory, X and
// synthetic logind session. No production startup flag or configuration is changed.
async function restart(page,side,port) {
    const home='/tmp/'+side;
    const id=await page.locator('.id-number').textContent();
    const pid=()=>Number(fs.readFileSync(home+'/app.pid','utf8').trim());
    const previous=pid();
    assert.ok(fs.existsSync('/.dockerenv') && Number.isSafeInteger(previous) && previous>1);
    assert.equal(fs.readFileSync('/proc/'+previous+'/comm','utf8').trim(),'foldreach');
    fs.writeFileSync(home+'/restart',String(previous),{flag:'wx'});
    process.kill(previous,'SIGTERM');
    await waitUntil(()=>pid()!==previous && page.isClosed());
    const next=await get(port);
    assert.equal(await next.locator('.id-number').textContent(),id);
    return next;
}

async function exercise() {
    let host=await get(9481);
    let viewer=await get(9482);
    await host.evaluate(() => {
        window.qaStages=[];
        for (const [target,name] of [[navigator.mediaDevices,'getDisplayMedia'],[RTCRtpSender.prototype,'replaceTrack'],
            [RTCPeerConnection.prototype,'setRemoteDescription'],[RTCPeerConnection.prototype,'setLocalDescription']]) {
            const original = target[name];
            target[name] = async function(...args) {
                window.qaStages.push(name);
                if(name==='setLocalDescription') {
                    this.addEventListener('icecandidate',e=>window.qaStages.push(e.candidate?'candidate':'completed'));
                    this.addEventListener('icegatheringstatechange',()=>window.qaStages.push(this.iceGatheringState));
                }
                try {
                    const value=await original.apply(this,args);
                    window.qaStages.push('ok');
                    return value;
                } catch(e) {
                    window.qaStages.push(e.name);
                    throw e;
                }
            };
        }
    });
    if(resources) {
        stage='sampling idle workbenches';
        await resources.start(host,viewer);
    }
    stage='opening';
    await host.getByText('开启邀请，核对后决定对方能否控制。',{exact:true}).waitFor();
    await button(host,'开启邀请').click();
    if (relay) {
        await button(host,'跨网').click();
        await host.getByLabel('允许通过设备 ID 连接').check();
        await host.getByLabel('协调服务域名').fill('desk.example.org');
        await host.getByLabel('服务访问密钥').fill(process.env.FOLDREACH_QA_TOKEN);
    }
    await button(host.getByRole('dialog'),'开启邀请').click();
    stage='registration';
    const invitation = relay ? await host.locator('[data-device-id]').innerText() : await host.getByLabel('本次配对码').inputValue();
    await viewer.evaluate(()=>navigator.clipboard.writeText('fixture'));
    await button(viewer,'粘贴').click();
    await viewer.waitForFunction(()=>document.querySelector('input[data-invitation]')?.value==='fixture');
    await viewer.getByLabel('设备 ID 或配对码',{exact:true}).fill(invitation);
    if (relay) await viewer.getByLabel('协调服务域名').fill('desk.example.org');
    await button(viewer,'请求控制').click();
    assert.equal(await button(viewer,'请求控制').getAttribute('aria-pressed'),'true');
    await button(viewer,'连接').click();
    stage='confirming';
    assert.ok((await viewer.locator('.verify').textContent())===(await host.locator('.verify').textContent()));
    await button(viewer,'校验码一致，确认连接').click();
    stage='selecting the per-device grant';
    await extensions.select(host);
    stage='confirm control';
    await button(host,'允许控制').click();
    stage='permission';
    await host.getByRole('heading',{name:'正在共享桌面'}).waitFor();
    const video = async () => {
        await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
        const dimensions=await viewer.locator('.view video').evaluate(v=>[v.videoWidth,v.videoHeight]);
        const [width,height]=resources?[2560,1440]:[1140,860];
        assert.ok(dimensions[0]<=width && dimensions[0]>=540 && Math.abs(dimensions[0]/dimensions[1]-width/height)<.03);
        console.log('Decoded virtual geometry',dimensions);
        await viewer.getByText(relay ? '中继' : '直连',{exact:true}).waitFor();
    };
    stage='screen';
    await video();
    console.log(relay ? 'PASS X11 video via TLS coordinator and forced TURN' : 'PASS virtual X11 video on a real LAN listener');
    if(resources) {
        stage='sampling synthetic desktop resources';
        await resources.exercise(host,viewer);
        assert.deepEqual(faults,[]);
        console.log(process.env.FOLDREACH_VIDEO_TEST ? 'PASS synthetic transitions and process tree samples' :
            'PASS static frame reduction, recovery and process tree samples');
        return;
    }
    stage='local viewport';
    await button(viewer,'放大画面').click();
    const remote=viewer.locator('.view video');
    await viewer.waitForFunction(()=>document.querySelector('.view video').style.transform.includes('scale(1.25)'));
    const before=await remote.evaluate(v=>v.style.transform);
    const rect=await remote.boundingBox();
    await viewer.mouse.move(rect.x+rect.width/2,rect.y+rect.height/2);
    await viewer.mouse.down({button:'middle'});
    await viewer.mouse.move(rect.x+rect.width/2+46,rect.y+rect.height/2+54);
    await viewer.mouse.up({button:'middle'});
    assert.notEqual(await remote.evaluate(v=>v.style.transform),before);
    await button(viewer,'还原画面').click();
    assert.equal(await remote.evaluate(v=>v.style.transform),'');
    console.log('PASS local zoom, middle-button pan and reset');
    stage='desktop tools';
    await extensions.tools(host,viewer);
    stage='keyboard and mouse';
    let pressed=0,released=0,clicks=0;
    device=spawn('stdbuf',['-oL','xev','-display',':94','-event','keyboard','-event','mouse','-geometry','175x125+12+12'],
        {stdio:['ignore','pipe','ignore']});
    createInterface({input:device.stdout}).on('line',line=>{
        if (line.startsWith('KeyPress event')) pressed++;
        if (line.startsWith('KeyRelease event')) released++;
        if (line.startsWith('ButtonPress event')) clicks++;
    });
    await delay(600);
    const view=viewer.locator('.view video');
    const box=await view.boundingBox();
    const scale=Math.min(box.width/1140,box.height/860);
    await view.click({position:{x:box.width/2-470*scale,y:box.height/2-345*scale}});
    await viewer.keyboard.press('a');
    await waitUntil(()=>pressed>0 && released>0 && clicks>0,5500);
    const previous = released;
    await viewer.keyboard.down('b');
    await waitUntil(()=>pressed>previous,2000);
    await button(viewer,'键盘').focus();
    await waitUntil(()=>released>previous,2000);
    await viewer.keyboard.up('b');
    console.log('PASS physical key down/up and pointer on the isolated XTest client');
    device.kill();
    stage='stopping';
    await button(host,'停止共享').click();
    const ready=async () => {
        await host.getByText('无人值守在线',{exact:true}).waitFor();
        await viewer.locator('.id-number').waitFor();
    };
    await ready();
    stage='viewer preferences';
    await extensions.preferences(viewer);
    stage='auxiliary window';
    await extensions.secondary(viewer);
    await ready();
    stage='closing the host workbench';
    const xdo = (...args) => execFileSync('xdotool',args,{env:{...process.env, DISPLAY:':94'},encoding:'utf8'}).trim();
    const hostWindow = xdo('search','--onlyvisible','--name','Foldreach').split('\n')[0];
    // Electron with backgroundThrottling disabled can expose document.visibilityState === 'visible'
    // while the X server has unmapped the top-level window. Test the OS state directly.
    const mapped = () => /Map State: IsViewable/.test(execFileSync('xwininfo',['-display',':94','-id',hostWindow],
        {encoding:'utf8'}));
    // Openbox sometimes misses the first shortcut after the video window closes.
    for(let attempt=0;attempt<3 && mapped();attempt++) {
        xdo('windowactivate','--sync',hostWindow);
        xdo('key','--delay','120','--clearmodifiers','alt+F4');
        for(let check=0;check<15 && mapped();check++) await delay(100);
    }
    await waitUntil(()=>!mapped());
    // A saved connection must work even after all user activation has expired.
    await delay(relay ? 23000 : 5400);
    if (relay) {
        await button(viewer,'已配对设备').click();
        await viewer.getByText('在线',{exact:true}).waitFor();
        await button(viewer,'工作台').click();
        console.log('PASS pair presence after a full coordinator heartbeat');
    }
    stage='view-only resume';
    await viewer.evaluate(()=>{
        const original=RTCPeerConnection.prototype.setRemoteDescription;
        window.qaConnections=[];
        RTCPeerConnection.prototype.setRemoteDescription=function(...args) {
            window.qaConnections.push(this);
            return original.apply(this,args);
        };
    });
    await button(viewer,'已配对设备').click();
    await button(viewer.getByRole('region',{name:'已连接主机'}),'仅查看').click();
    await video();
    await waitUntil(mapped);
    assert.equal(await host.getByRole('heading',{name:'正在共享桌面'}).count(),1);
    console.log('PASS standby continues after window close and incoming sharing is visible');
    assert.equal(await button(viewer,'键盘').count(),0);
    stage='ICE interruption and bounded recovery';
    await viewer.evaluate(()=>{
        const first=window.qaConnections[0];
        Object.defineProperty(first,'iceConnectionState',{value:'disconnected'});
        first.dispatchEvent(new Event('iceconnectionstatechange'));
    });
    await viewer.getByText(/网络中断，正在重连/).waitFor();
    await viewer.waitForFunction(()=>window.qaConnections.length===2 && window.qaConnections[0].signalingState==='closed');
    await video();
    assert.equal(await button(viewer,'键盘').count(),0);
    assert.equal(await host.locator('.verify').count(),0);
    console.log('PASS fresh view session after a simulated ICE failure, no elevation');
    await button(viewer,'断开').click();
    await button(viewer,'工作台').click();
    await ready();
    console.log('PASS view-only resume without a new prompt');
    stage='restart both packaged applications';
    [host,viewer]=await Promise.all([restart(host,'left',9481),restart(viewer,'right',9482)]);
    await ready();
    stage='control after restart';
    if (relay) {
        await viewer.getByLabel('设备 ID 或配对码',{exact:true}).fill(invitation.toLowerCase());
        assert.equal(await viewer.getByLabel('协调服务域名').inputValue(),'desk.example.org');
        await button(viewer,'请求控制').click();
        await button(viewer,'连接').click();
    } else await button(viewer,'控制').click();
    await video();
    await button(viewer,'键盘').waitFor();
    console.log('PASS both identities and direct control without re-pairing after full app restart');
    stage='managed grant';
    await extensions.restriction(viewer,host,video,waitUntil);
    stage='lock';
    fs.writeFileSync('/tmp/locked-:94','');
    await viewer.locator('.id-number').waitFor();
    await waitUntil(async()=>!(await button(host,'开启邀请').isEnabled()));
    fs.unlinkSync('/tmp/locked-:94');
    await ready();
    console.log('PASS locked desktop teardown and re-registration after simulated unlock');
    stage='pause';
    await button(viewer,'控制').click();
    await video();
    await button(host,'停止并暂停无人值守').click();
    await host.getByText('无人值守已暂停',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    stage='restart a paused host';
    host=await restart(host,'left',9481);
    await host.getByText('无人值守已暂停',{exact:true}).waitFor();
    assert.equal(await host.getByText('无人值守在线',{exact:true}).count(),0);
    console.log('PASS pause survives host restart');
    await button(host,'已配对设备').click();
    await button(host,'撤销授权').click();
    await host.getByText('已撤销这台设备的无人值守授权',{exact:true}).waitFor();
    stage='reverse existing pairing';
    await require('./reverse.cjs').reverse(viewer,host,relay);
    await button(viewer,'停止并暂停无人值守').click();
    await viewer.getByText('无人值守已暂停',{exact:true}).waitFor();
    await host.locator('.id-number').waitFor();
    assert.deepEqual(faults,[]);
    console.log('PASS pause, revoke and both packaged desktop roles');
}
exercise().then(()=>process.exit(0),async error=>{
    console.error('Stage failed:',stage,error.name,faults);
    for (const page of pages) {
        if (page.isClosed()) continue;
        try {
            console.error('Video state',await page.evaluate(()=>{
                const video=document.querySelector('.view video');
                return video && [video.videoWidth,video.videoHeight,video.paused,video.readyState,
                    document.querySelector('.path')?.textContent,document.visibilityState];
            }));
            console.error('Media steps',await page.evaluate(()=>window.qaStages));
            console.error('Visible status',await page.evaluate(()=>Array.from(document.querySelectorAll('h1,h2,[role=alert]'),e=>e.textContent)));
            console.error('Host capability',await page.locator('.host-entry p').allTextContents());
            console.error('Available buttons',await page.evaluate(()=>Array.from(document.querySelectorAll('button'),e=>e.textContent)));
        } catch {}
    }
    device?.kill();
    process.exit(1);
});
