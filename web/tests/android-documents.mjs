import assert from 'node:assert/strict';
import {randomBytes} from 'node:crypto';
import {execFileSync} from 'node:child_process';
import {setTimeout as delay} from 'node:timers/promises';
import {chromium} from 'playwright-core';
import {button} from './support.mjs';

const serial=process.env.ANDROID_SERIAL;
assert.match(serial??'',/^emulator-\d+$/);
const command=(...args)=>execFileSync('adb',['-s',serial,...args],{timeout:25000,stdio:['ignore','pipe','pipe']});
const adb=(...args)=>command(...args).toString().trim();
assert.equal(adb('emu','avd','name').split(/\r?\n/)[0],'FoldreachQA');
const shell=(...args)=>adb('shell',...args);
const origin='https://appassets.androidplatform.net/index.html';
const pass=randomBytes(18).toString('hex');
const file='/sdcard/Download/Foldreach/Foldreach.frbk';
assert.equal(shell('if [ -e '+file+' ];then echo used; fi'),'');
const ports=[];
const until=async check=>{
    for(let i=0;i<50;i++) {
        try {if(await check()) return;} catch {}
        await delay(240);
    }
    throw Error('emulator startup timeout');
};
async function open(suffix) {
    const pkg='org.foldreach.controller.'+suffix+'qa';
    shell('am','start','-W',pkg+'/org.foldreach.controller.MainActivity');
    const pid=shell('pidof',pkg);
    assert.match(pid,/^\d+$/);
    const port=adb('forward','tcp:0','localabstract:webview_devtools_remote_'+pid);
    ports.push(port);
    const endpoint='http://127.0.0.1:'+port;
    await until(async()=> (await fetch(endpoint+'/json/version')).ok);
    const browser=await chromium.connectOverCDP(endpoint);
    let page;
    await until(()=>!!(page=browser.contexts()[0]?.pages().find(item=>item.url()===origin)));
    page.setDefaultTimeout(9000);
    const id=await page.locator('.id-number').innerText();
    await button(page,'设置').click();
    return {page,id};
}
async function tap(part,tries=4) {
    for(let i=0;i<tries;i++) {
        const xml=adb('exec-out','uiautomator','dump','/dev/tty');
        for(const node of xml.match(/<node [^>]+/g)??[]) {
            if(!part.test(node) || node.includes('enabled="false"')) continue;
            const box=node.match(/bounds="\[(\d+),(\d+)]\[(\d+),(\d+)]"/)?.slice(1).map(Number);
            if(box && box[2]>box[0]) {
                shell('input','tap',Math.floor((box[0]+box[2])/2),Math.floor((box[1]+box[3])/2));
                return true;
            }
        }
        await delay(250);
    }
    if(tries===1) return false;
    const xml=adb('exec-out','uiautomator','dump','/dev/tty');
    console.error('QA system controls',Array.from(xml.matchAll(/(?:text|content-desc)="([^"]+)"/g)).map(m=>m[1])
        .filter(v=>/Downloads|Foldreach|recent|file|下载|文件|其他|打开|根目录|存储/i.test(v)).map(v=>v.slice(0,36)).slice(0,20));
    throw Error('Cannot find QA system document control');
}
let archive;
try {
    const {page,id}=await open('export');
    await button(page,'创建备份').click();
    await page.getByLabel('备份口令',{exact:true}).fill(pass);
    await page.getByLabel('再次输入口令').fill(pass);
    await button(page,'导出加密备份').click();
    await tap(/resource-id="android:id\/button1"/);
    await page.getByText(/已请求保存加密备份/).waitFor();
    archive=command('exec-out','cat',file);
    assert.ok(archive.length>80 && archive.subarray(0,6).toString()==='FRBK01');
    assert.ok(!archive.includes(pass) && !archive.includes('seed'));
    console.log('PASS Android native save confirmation and encrypted scoped download');
    const {page:target,id:fresh}=await open('restore');
    assert.ok(id!==fresh);
    await button(target,'从备份恢复').click();
    await button(target,'选择备份文件').click();
    const item=/(text|content-desc)="Foldreach\.frbk[" ,]/;
    if(!await tap(item,1)) {
        await tap(/content-desc="(Show roots|显示根目录|显示根路径|打开抽屉|Open navigation drawer)"/);
        await tap(/text="(Downloads|下载|下载内容)"/);
        if(!await tap(item,1)) {
            await tap(/(text|content-desc)="Foldreach[" ,]/);
            await tap(item);
        }
    }
    await target.getByLabel('备份口令',{exact:true}).fill(pass);
    await button(target,'确认恢复').click();
    await target.getByText(/身份和已配对设备已恢复/).waitFor();
    await button(target,'工作台').click();
    assert.ok(await target.locator('.id-number').innerText()===id);
    console.log('PASS system document provider selection and same public identity in a fresh app sandbox');
} finally {
    for(const port of ports) adb('forward','--remove','tcp:'+port);
    if(archive && command('exec-out','cat',file).equals(archive)) shell('rm',file);
}
process.exit(0);
