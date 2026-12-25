'use strict';
const {chromium}=require('/playwright');
const assert=require('node:assert/strict');
const {setTimeout:delay}=require('node:timers/promises');
const fs=require('node:fs');
const button=(page,name)=>page.getByRole('button',{name,exact:true});
// The headless compositor may stop frame callbacks while a window is idle.
// Activate via keyboard focus without waiting for two animation frames.
async function select(locator) {
    await locator.waitFor();
    assert.ok(await locator.isEnabled());
    await locator.press('Enter');
}
let stage='startup';
async function until(check) {
    for(let i=0;i<175;i++) {
        try {if(await check()) return;} catch {}
        await delay(100);
    }
    throw Error('timeout');
}
async function get(port) {
    const address='http://127.0.0.1:'+port;
    await until(async()=> (await fetch(address+'/json/version')).ok);
    const browser=await chromium.connectOverCDP(address);
    let page;
    await until(()=>!!(page=browser.contexts()[0]?.pages().find(p=>p.url().startsWith('foldreach://app/'))));
    page.setDefaultTimeout(15500);
    await page.locator('.id-number').waitFor();
    page.on('pageerror',error=>console.error('renderer error',error.name));
    page.on('crash',()=>console.error('renderer crash'));
    return page;
}
(async()=>{
    assert.ok(fs.existsSync('/.dockerenv'));
    const [host,viewer]=await Promise.all([get(9481),get(9482)]);
    stage='seat and portal properties';
    await host.getByText(/Wayland 仅支持手动共享/).waitFor();
    for(const decision of ['cancel','accept']) {
        stage='invitation '+decision;
        await select(button(host,'开启邀请'));
        stage='selecting invitation '+decision;
        await select(button(host.getByRole('dialog'),'开启邀请'));
        stage='code '+decision;
        await viewer.getByLabel('设备 ID 或配对码',{exact:true}).fill(await host.getByLabel('本次配对码').inputValue());
        await button(viewer,'请求控制').click();
        await button(viewer,'连接').click();
        stage='verification '+decision;
        assert.ok((await viewer.locator('.verify').textContent())===(await host.locator('.verify').textContent()));
        await button(viewer,'校验码一致，确认连接').click();
        stage='host review '+decision;
        await host.getByText(/Wayland 仅支持本次查看/).waitFor();
        assert.equal(await host.getByRole('checkbox').count(),0);
        assert.equal(await button(host,'允许控制').count(),0);
        assert.ok(!fs.existsSync('/tmp/left/choosing'));
        await select(button(host,'仅查看'));
        stage='synthetic system picker '+decision;
        await until(()=>fs.existsSync('/tmp/left/choosing'));
        assert.ok(await viewer.evaluate(()=>!document.querySelector('.view video')?.videoWidth));
        fs.writeFileSync('/tmp/left/decision',decision,{flag:'wx'});
        if(decision==='accept') {
            stage='PipeWire frames';
            await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
            assert.equal(await button(viewer,'键盘').count(),0);
            await host.getByText('正在共享桌面').waitFor();
            console.log('PASS headless Wayland PipeWire video, control request limited to view');
            stage='lock clears portal';
            fs.writeFileSync('/tmp/locked-','');
        }
        stage='idle '+decision;
        await host.locator('.id-number').waitFor();
        await viewer.locator('.id-number').waitFor();
        if(decision==='cancel') console.log('PASS cancelling the synthetic picker returns both sides without frames');
        else {
            await until(async()=>!(await button(host,'开启邀请').isEnabled()));
            console.log('PASS simulated lock ends the session and disables new invitations');
        }
    }
    await Promise.all([host.close(),viewer.close()]);
})().then(()=>process.exit(0),error=>{
    console.error('FAIL',stage,error.name,error.message.split('\n').slice(0,6).join(' ').slice(0,370));
    process.exit(1);
});
