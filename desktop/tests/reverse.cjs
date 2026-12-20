'use strict';

const assert = require('node:assert/strict');
const button = (page,name) => page.getByRole('button',{name,exact:true});

// The previous viewer becomes a host, with a separate inbound grant. Reuse the original
// public keys without generating a new invitation in either direction.
async function reverse(host,viewer,relay) {
    const server='desk.example.org';
    const grant = async (mode) => {
        await button(host,'已配对设备').click();
        await button(host,mode === 'view' ? '授权无人值守' : '管理授权').last().click();
        const editor=host.getByRole('dialog');
        const submit=button(editor,'保存授权');
        let addr;
        if (relay) {
            await button(editor,'跨网').click();
            await editor.getByLabel('协调服务域名').fill(server);
            if (mode === 'view') await editor.getByLabel('服务访问密钥').fill(process.env.FOLDREACH_QA_TOKEN);
            addr=server;
        } else addr=await editor.locator('select').inputValue();
        if (mode === 'control') await button(editor,'允许控制').click();
        await submit.click();
        await host.getByText('已保存这台设备的无人值守授权',{exact:true}).waitFor();
        await button(host,'工作台').click();
        await host.getByText('无人值守在线',{exact:true}).waitFor();
        return addr;
    };
    const addr=await grant('view');
    await button(viewer,'已配对设备').click();
    assert.equal(await button(viewer,'控制').count(),0);
    await button(viewer,'添加连接地址').click({timeout:3500});
    const dialog=viewer.getByRole('dialog');
    if (relay) await button(dialog,'跨网').click();
    await dialog.getByLabel(relay ? '协调服务域名' : '远程设备的局域网地址').fill(addr);
    await button(dialog,'保存地址').click();
    await viewer.getByText('已更新远程接入地址',{exact:true}).waitFor();
    await button(viewer,'工作台').click();
    await button(viewer,'控制').click();
    await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
    await viewer.getByText(relay ? '中继' : '直连',{exact:true}).waitFor();
    assert.equal(await button(viewer,'键盘').count(),0);
    await host.getByText('对方只能查看画面。停止共享后将立即断开。',{exact:true}).waitFor();
    await button(viewer,'断开').click();
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await viewer.locator('.id-number').waitFor();
    console.log('PASS reversed the original pairing and capped control at view-only');
    await grant('control');
    await button(viewer,'控制').click();
    await viewer.waitForFunction(()=>document.querySelector('.view video')?.videoWidth>0);
    await button(viewer,'键盘').waitFor();
    await viewer.getByText(relay ? '中继' : '直连',{exact:true}).waitFor();
    console.log('PASS separate control authorization on the same pairing');
}
module.exports = {reverse};
