import { build } from 'esbuild';
import { copyFile, mkdir, readFile, readdir, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Script } from 'node:vm';

process.chdir(path.dirname(fileURLToPath(import.meta.url)));
const novnc = path.resolve('node_modules/@novnc/novnc');
await mkdir('build',{recursive:true});
// Preserve noVNC's async codec check while producing a classic local script for ArkWeb and Android.
const coordinator = (process.env.FOLDREACH_COORDINATOR || '').trim().toLowerCase();
if (coordinator && (coordinator.length > 253 || !/\.[a-z][^.]*$/.test(coordinator) ||
    coordinator.split('.').some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)))) {
    throw Error('FOLDREACH_COORDINATOR must be a bare DNS name');
}
const result = await build({
    define: { __FOLDREACH_COORDINATOR__: JSON.stringify(coordinator) },
    entryPoints:['src/main.tsx'], outfile:'build/app.js', bundle:true, metafile:true, minify:true,
    platform:'browser', target:'es2022', format:'esm', legalComments:'inline', charset:'utf8',
    alias:{'novnc-logging':path.join(novnc,'core/util/logging.js')},
    banner:{js:'(async () => {'},footer:{js:"})().catch(() => { document.getElementById('unsupported').textContent = '无法启动 Foldreach，请使用支持 WebRTC 的新版浏览器。' })"}
});
new Script(await readFile('build/app.js','utf8'),{filename:'app.js'});
await copyFile('index.html','build/index.html');
await copyFile('../Apps/Assets.xcassets/AppIcon.appiconset/mac-256.png','build/icon.png');
await copyFile('../LICENSE','build/LICENSE');
await copyFile('../NOTICE','build/NOTICE');

const licenses = ['Foldreach · 第三方许可',
    'The unmodified noVNC source is available from https://registry.npmjs.org/@novnc/novnc/-/novnc-1.7.0.tgz and https://github.com/novnc/noVNC/tree/v1.7.0'];
const directories = new Set();
for (const file of Object.keys(result.metafile.inputs)) {
    const index = file.lastIndexOf('node_modules/');
    if (index < 0) continue;
    const parts = file.slice(index+13).split('/');
    directories.add(file.slice(0,index+13)+parts.slice(0,parts[0].startsWith('@') ? 2 : 1).join('/'));
}
for (const root of [...directories].sort()) {
    const pkg = JSON.parse(await readFile(path.join(root,'package.json'),'utf8'));
    licenses.push(pkg.name + ' ' + pkg.version);
    const candidates = (await readdir(root)).filter(file => /^(LICENSE|LICENCE|COPYING|NOTICE)(\.|$)/i.test(file));
    if (pkg.name === '@novnc/novnc') {
        candidates.push('AUTHORS','vendor/pako/LICENSE');
        for (const file of await readdir(path.join(root,'docs'))) if (file.startsWith('LICENSE')) candidates.push('docs/'+file);
    }
    if (!candidates.length) throw Error('Missing license for ' + pkg.name);
    for (const file of candidates) licenses.push(await readFile(path.join(root,file),'utf8'));
}
await writeFile('build/NOTICE.txt',licenses.join('\n\n'));
console.log('Built Foldreach with %d licensed packages (%d KiB JS).', directories.size, Math.ceil((await stat('build/app.js')).size / 1024));
