#!/usr/bin/env node
'use strict';

// Verify the exact import package, then (only on an explicit upload command) stage it outside the source tree.
const {execFileSync} = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {isDeepStrictEqual} = require('node:util');
const {version, build} = require('./version.json');
const {normalize} = require('../wechat/miniprogram/origin.js');
const root = path.resolve(__dirname, '..');
const source = path.join(root, 'wechat/miniprogram');

function check(condition) {
    if (!condition) throw Error('Unexpected WeChat release input');
}

function readPackage(archive, appid, sites) {
    check(/^wx[0-9a-f]{16}$/.test(appid) && sites.length > 0 && new Set(sites).size === sites.length &&
        sites.every(site => site.length > 0 && normalize(site) === site));
    check(path.basename(archive) === 'Foldreach-' + version + '-wechat-configured.zip');
    archive = path.resolve(archive);
    const pages = JSON.parse(fs.readFileSync(path.join(source, 'app.json'))).pages;
    const files = ['app.js', 'app.json', 'app.wxss', 'theme.json', 'origin.js', 'sites.js', 'icon.png',
        'pages/home/index.wxss'];
    for (const page of pages) {
        check(/^pages\/[a-z]+\/index$/.test(page));
        for (const ext of ['js','json','wxml']) files.push(page + '.' + ext);
    }
    const allowed = ['project.config.json', ...files.map(file => 'miniprogram/' + file)];
    const names = execFileSync('unzip', ['-Z1', archive], {encoding:'utf8'}).trimEnd().split('\n');
    check(isDeepStrictEqual(names.sort(), allowed.sort()));
    const entries = new Map();
    for (const name of allowed) {
        const bytes = execFileSync('unzip', ['-p', archive, name], {maxBuffer: 1024 * 1024});
        if (name === 'project.config.json') {
            const expected = JSON.parse(fs.readFileSync(path.join(root, 'wechat', name)));
            check(isDeepStrictEqual(JSON.parse(bytes), {...expected, appid}));
        } else if (name === 'miniprogram/sites.js') {
            check(bytes.toString() === 'module.exports = ' + JSON.stringify(sites) + ';\n');
        } else if (name === 'miniprogram/icon.png') {
            check(bytes.equals(fs.readFileSync(path.join(root, 'Apps/Assets.xcassets/AppIcon.appiconset/mac-256.png'))));
        } else {
            check(bytes.equals(fs.readFileSync(path.join(root, 'wechat', name))));
        }
        entries.set(name, bytes);
    }
    return entries;
}

async function upload(ci, entries, appid, privateKeyPath) {
    const projectPath = fs.mkdtempSync(path.join(os.tmpdir(), 'foldreach-wechat-'));
    try {
        for (const [name, data] of entries) {
            const file = path.join(projectPath, name);
            fs.mkdirSync(path.dirname(file), {recursive:true});
            fs.writeFileSync(file, data, {mode:0o600, flag:'wx'});
        }
        const project = new ci.Project({type:'miniProgram', appid, projectPath, privateKeyPath});
        await ci.upload({project, version, desc:'Foldreach ' + version + ' (' + build + ')',
            setting:{es6:true, minify:true}, onProgressUpdate:() => {}});
    } finally {
        fs.rmSync(projectPath, {recursive:true, force:true});
    }
}

async function main([command, file, appid, ...sites]) {
    if (!['check','upload'].includes(command) || !file || !appid) {
        throw Error('Usage: check|upload ZIP APPID https://your-business-domain [...]');
    }
    const entries = readPackage(file, appid, sites);
    console.log('PASS WeChat application ID, pinned domains and exact source inventory');
    if (command === 'upload') {
        const key = fs.realpathSync(process.env.FOLDREACH_WECHAT_PRIVATE_KEY || '');
        check(!key.startsWith(root + path.sep) && fs.statSync(key).isFile());
        // Optional SDK should be supplied by the release host from its locked dependency set.
        await upload(require('miniprogram-ci'), entries, appid, key);
        console.log('Uploaded a developer build. Review and public release are separate platform actions.');
    }
}

if (require.main === module) main(process.argv.slice(2)).catch(() => {
    console.error('WeChat operation failed. Check the package, AppID, business domains and upload settings.');
    process.exitCode = 1;
});
module.exports = {readPackage, upload};
