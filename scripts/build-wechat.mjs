import { execFileSync } from 'node:child_process';
import { mkdir, copyFile, cp, writeFile, readFile, rm } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import origin from '../wechat/miniprogram/origin.js';
import QRCode from '../web/node_modules/qrcode/lib/index.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
process.chdir(root);
const config = JSON.parse(await readFile('wechat/project.config.json','utf8'));
const [appid,...allowed] = process.argv.slice(2);
const sites = allowed.map(origin.normalize);
if (appid !== undefined) {
    if (!/^wx[0-9a-f]{16}$/.test(appid) || sites.length === 0 || sites.includes('') || new Set(sites).size !== sites.length) {
        throw Error('Expected an AppID followed by one or more distinct HTTPS business domains.');
    }
    config.appid = appid;
}
const name = 'Foldreach-0.5.2-wechat' + (appid ? '-configured' : '');
const target = path.resolve('dist/wechat');
const work = path.resolve('.build/wechat',name);
await mkdir(target,{recursive:true});
await rm(work,{recursive:true, force:true});
await mkdir(path.join(work,'miniprogram'),{recursive:true});
await copyFile('LICENSE',path.join(work,'LICENSE'));
await copyFile('NOTICE',path.join(work,'NOTICE'));
await copyFile('Apps/Assets.xcassets/AppIcon.appiconset/mac-256.png','wechat/miniprogram/icon.png');
const app = JSON.parse(await readFile('wechat/miniprogram/app.json','utf8'));
const paths = ['app.js','app.json','app.wxss','theme.json','origin.js','sites.js','icon.png'];
for (const page of app.pages) {
    if (!/^pages\/[a-z]+\/index$/.test(page)) throw Error('Unexpected page name');
    for (const ext of ['js','json','wxml']) paths.push(page+'.'+ext);
}
paths.push('pages/home/index.wxss');
for (const item of paths) {
    const source = path.join('wechat/miniprogram',item);
    if (item.endsWith('.json')) JSON.parse(await readFile(source,'utf8'));
    if (item.endsWith('.js')) execFileSync(process.execPath,['--check',source]);
    await cp(source,path.join(work,'miniprogram',item));
}
await writeFile(path.join(work,'project.config.json'),JSON.stringify(config,null,4)+'\n');
if (appid) {
    await writeFile(path.join(work,'miniprogram/sites.js'),'module.exports = '+JSON.stringify(sites)+';\n');
    for (const site of sites) {
        await QRCode.toFile(path.join(target,new URL(site).hostname+'.png'),site,{width:640,margin:4});
    }
}
const archive = name+'.zip';
execFileSync('python3',['-B','scripts/portable.py',work,path.join(target,archive),
    'LICENSE','NOTICE','project.config.json',...paths.map(p=>'miniprogram/'+p)]);
execFileSync('unzip',['-tq',path.join(target,archive)],{stdio:'inherit'});
console.log(appid ? 'Pinned HTTPS sites and created their gateway QR codes.' : 'Developer import package with a placeholder AppID.');
