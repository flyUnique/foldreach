'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const button=(page,name)=>page.getByRole('button',{name,exact:true});
const managed=!!process.env.FOLDREACH_MANAGED_TEST;
const audio=!!process.env.FOLDREACH_AUDIO_TEST;

async function select(host) {
    await host.getByLabel('授权这台设备无人值守').check();
    await host.locator('.options summary').click();
    await host.getByLabel('允许切换至其他显示器').check();
    if(audio) await host.getByLabel('允许播放本机系统声音').check();
    if(managed) await host.getByLabel('交由协调服务集中管理').check();
}
async function tools(host,viewer) {
    await button(viewer,'会话工具').click();
    await button(host,'会话工具').click();
    const left=host.getByRole('dialog'),right=viewer.getByRole('dialog');
    await right.getByLabel('画质',{exact:true}).selectOption('smooth');
    await right.getByLabel('要发送的文本').fill('临时测试文本');
    await button(right,'发送文本').click();
    await button(left,'接收').click();
    assert.ok(await left.getByLabel('收到的文本').inputValue()==='临时测试文本');
    await button(left,'复制文本').click();
    await left.getByText('已复制到本机剪贴板。',{exact:true}).waitFor();
    await button(left,'粘贴').click();
    await host.waitForFunction(()=>document.querySelector('textarea[data-draft]')?.value==='临时测试文本');
    assert.equal(await button(right,'接收').count(),0);
    await left.getByLabel('要发送的文本').fill('');
    console.log('PASS manual copy and trusted paste only edit the draft');
    await left.getByLabel('发送文件').setInputFiles({name:'virtual.bin',mimeType:'application/octet-stream',
        buffer:Buffer.alloc(2500000,91)});
    await button(right,'接收').click();
    await button(right,'另存为').waitFor();
    await left.getByText('已送达',{exact:true}).waitFor();
    await button(right,'丢弃').click();
    await left.getByLabel('要发送的文本').fill('不接收');
    await button(left,'发送文本').click();
    await button(right,'拒绝').click();
    await left.getByText('传输已取消',{exact:true}).waitFor();
    console.log('PASS live text, 2.5 MB synthetic file digest, declined item, profile');
    if(audio) {
        await viewer.evaluate(()=>{
            window.played=0;
            const create=AudioContext.prototype.createBufferSource;
            AudioContext.prototype.createBufferSource=function(){window.played++;return create.call(this);};
        });
        await button(right,'播放系统声音').click();
        await button(right,'关闭系统声音').waitFor();
        await viewer.waitForFunction(()=>window.played>=4);
        await button(right,'关闭系统声音').click();
        await button(right,'播放系统声音').waitFor();
        console.log('PASS isolated output monitor -> data channel -> viewer WebAudio playback');
    }
    await button(left,'关闭').click();
    await button(right,'关闭').click();
}

async function preferences(viewer) {
    await button(viewer,'设置').click();
    const login=viewer.getByLabel('登录当前账户时启动工作台');
    assert.ok(!await login.isChecked());
    await login.check();
    await viewer.getByText('登录此账户时将打开工作台。').waitFor();
    await login.uncheck();
    await viewer.getByText('已关闭登录时启动。').waitFor();
    await button(viewer,'已配对设备').click();
    await viewer.getByRole('button',{name:/^编辑设备/}).click();
    const modal=viewer.getByRole('dialog');
    await modal.getByLabel('设备名称').fill('共享电脑');
    await modal.getByLabel('分组').fill('工作室');
    await button(modal,'保存资料').click();
    const shortcuts=viewer.getByRole('region',{name:'已连接主机'});
    await shortcuts.getByText('共享电脑',{exact:true}).waitFor();
    await shortcuts.getByRole('button',{name:/^移除主机/}).click();
    await shortcuts.getByText('共享电脑',{exact:true}).waitFor({state:'detached'});
    await viewer.getByText('共享电脑',{exact:true}).waitFor();
    await viewer.getByLabel('搜索设备').fill('missing');
    await viewer.getByText('没有符合条件的设备').waitFor();
    await button(viewer,'清除筛选').click();
    await viewer.getByLabel('按分组筛选').selectOption('工作室');
    await button(viewer,'独立窗口查看').waitFor();
    await button(viewer,'工作台').click();
    console.log('PASS isolated account login preference, profile, search and grouping');
}
async function secondary(viewer) {
    await button(viewer,'已配对设备').click();
    const context=viewer.context();
    const page=context.waitForEvent('page',{timeout:9000});
    await button(viewer,'独立窗口查看').click();
    const extra=await page;
    extra.setDefaultTimeout(14000);
    await extra.waitForFunction(()=>document.querySelector('video')?.videoWidth>0);
    await viewer.getByRole('region',{name:'已连接主机'}).getByText('共享电脑',{exact:true}).waitFor();
    assert.equal(await button(extra,'键盘').count(),0);
    await button(extra,'会话工具').click();
    assert.equal(await button(extra,'选择文件').count(),0);
    await button(extra,'关闭').click();
    await button(extra,'断开').click();
    await button(extra,'关闭窗口').click();
    await button(viewer,'工作台').click();
    console.log('PASS auxiliary window receives video only, with separate session and no transfer controls');
}
async function restriction(viewer,host,video,waitUntil) {
    if(!managed) return;
    const cap=async index=>{
        const name=['view','blocked','control'][index-1];
        fs.writeFileSync('/policy/'+index+'-'+name,'',{flag:'wx'});
        await waitUntil(()=>fs.existsSync('/policy/'+index+'-ready'));
    };
    await cap(1);
    await viewer.locator('.id-number').waitFor({timeout:18000});
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await button(viewer,'控制').click();
    await video();
    assert.equal(await button(viewer,'键盘').count(),0);
    await cap(2);
    await viewer.locator('.id-number').waitFor({timeout:18000});
    await host.getByText('等待接入网络',{exact:true}).waitFor();
    await cap(3);
    await host.getByText('无人值守在线',{exact:true}).waitFor();
    await button(viewer,'控制').click();
    await video();
    await button(viewer,'键盘').waitFor();
    console.log('PASS operator limits active control to view, blocks that grant mid-stream, then explicitly reopens it');
}
module.exports={tools,select,preferences,secondary,restriction};
