// Exercise the minified, non-debuggable APK through the OS UI, only on the disposable QA emulator.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {randomUUID} from 'node:crypto';
import {mkdtemp,readFile,unlink,rmdir} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import QRCode from 'qrcode';
import {encodeInvite,b64,now} from '../src/core/protocol.ts';

const serial=process.env.ANDROID_SERIAL;
assert.match(serial ?? '',/^emulator-\d+$/);
const id='org.foldreach.controller';
const name='FoldreachQA-'+randomUUID().slice(0,8)+'.png';
const uri='/sdcard/Download/'+name;
function execute(...args) {
    return execFileSync('adb',['-s',serial,...args],{timeout:30000,stdio:['ignore','pipe','pipe']});
}
function adb(...args) { return execute(...args).toString().trim(); }
const shell=(...args)=>adb('shell',...args);
assert.equal(adb('emu','avd','name').split(/\r?\n/)[0],'FoldreachQA');
const screen=()=>adb('exec-out','uiautomator','dump','/dev/tty');
function locate(xml,match) {
    const nodes=xml.match(/<node [^>]+/g) ?? [];
    for (const node of nodes) {
        if (!match(node) || node.includes('enabled="false"')) continue;
        const rect=node.match(/bounds="\[(\d+),(\d+)]\[(\d+),(\d+)]"/)?.slice(1).map(Number);
        if (rect && rect[2]>rect[0] && rect[3]>rect[1]) return [Math.floor((rect[0]+rect[2])/2),Math.floor((rect[1]+rect[3])/2)];
    }
}
async function until(find,description) {
    for (let i=0;i<5;i++) {
        const result=find(screen());
        if (result) return result;
        await delay(350);
    }
    throw Error('QA emulator did not show '+description);
}
const named=(...words)=>node=>words.some(word=>node.includes('text="'+word+'"') || node.includes('content-desc="'+word+'"'));
function tap(point) { shell('input','tap',...point.map(String)); }
const launcher=()=>shell('am','start','-W',id+'/.MainActivity');
const fixture=path.resolve(import.meta.dirname,'../../dist/android/Foldreach-0.5.2-preview.apk');
assert.ok(adb('install','-r',fixture).includes('Success'));
await delay(1100);
shell('am','force-stop',id);
launcher();
const info=shell('dumpsys','package',id);
assert.ok(info.includes('versionName=0.5.2-preview') && !info.includes('DEBUGGABLE'));
const home=await until(xml=>xml.includes('工作台') && xml.includes('从图片识别') ? xml : null,'workbench');
if (process.argv.includes('--paired')) assert.ok(home.includes('快速连接'));
const pid=shell('pidof',id);
assert.match(pid,/^\d+$/);
assert.ok(!shell('cat','/proc/net/unix').includes('webview_devtools_remote_'+pid));
console.log('PASS preview startup, native bridge and WebView debugging disabled'+(home.includes('快速连接')?', paired devices retained.':'.'));

// This image has no valid public key, no secret and no listening peer. Never press Connect.
const folder=await mkdtemp(path.join(tmpdir(),'foldreach-image-'));
const file=path.join(folder,name);
let pushed=false;
try {
    const empty=b64(new Uint8Array(32));
    const image=encodeInvite({key:empty,secret:empty,expires:now()+270,route:{kind:'lan',address:'10.77.77.77'}});
    await QRCode.toFile(file,image,{width:640,margin:4});
    adb('push',file,uri);
    pushed=true;
    shell('am','broadcast','-a','android.intent.action.MEDIA_SCANNER_SCAN_FILE','-d','file://'+uri);
    const button=locate(home,named('从图片识别'));
    assert.ok(button);
    tap(button);
    const item=node=>node.includes('content-desc="'+name+',') || node.includes('text="'+name+'"');
    const picker=await until(xml=>xml.includes('documentsui') ? xml : null,'document picker');
    let icon=locate(picker,item);
    if (!icon) {
        const menu=locate(picker,named('Show roots','显示根目录','显示根路径','打开抽屉'));
        assert.ok(menu);
        tap(menu);
        tap(await until(xml=>locate(xml,named('Downloads','下载','下载内容')),'Downloads'));
        icon=await until(xml=>locate(xml,item),'synthetic QR');
    }
    tap(icon);
    await until(xml=>xml.includes('局域网 · 10.77.77.77'),'recognized LAN address');
    console.log('PASS Android system document picker and local QR import in the distributed preview.');
} finally {
    if (pushed && execute('exec-out','cat',uri).equals(await readFile(file))) shell('rm',uri);
    await unlink(file).catch(()=>{});
    await rmdir(folder);
    shell('am','force-stop',id);
}
