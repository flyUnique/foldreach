'use strict';
const assert = require('node:assert/strict');
const {test} = require('node:test');
const {execFileSync} = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {version} = require('../version.json');
const {readPackage, upload} = require('../wechat.cjs');

test('build a pinned WeChat import in isolation, check exact inventory and simulate SDK upload offline', async t => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'foldreach-wechat-test-'));
    t.after(() => fs.rmSync(dir, {recursive:true, force:true}));
    const root = path.resolve(__dirname,'../..');
    for (const relative of ['scripts/build-wechat.mjs','scripts/portable.py','wechat/miniprogram','wechat/project.config.json',
        'Apps/Assets.xcassets/AppIcon.appiconset/mac-256.png']) {
        fs.cpSync(path.join(root,relative), path.join(dir,relative), {recursive:true});
    }
    fs.mkdirSync(path.join(dir, 'web'));
    fs.symlinkSync(path.join(root,'web/node_modules'),path.join(dir,'web/node_modules'),'dir');
    const appid = 'wx0123456789abcdef';
    const sites = ['https://control.example.org'];
    execFileSync(process.execPath, ['scripts/build-wechat.mjs', appid, ...sites], {cwd: dir});
    const archive = path.join(dir, 'dist/wechat/Foldreach-' + version + '-wechat-configured.zip');
    const files = readPackage(archive, appid, sites);
    assert.throws(() => readPackage(archive, 'touristappid', sites));
    assert.throws(() => readPackage(archive, appid, ['https://wrong.example.org']));
    assert.throws(() => readPackage(archive, appid, []));
    let location;
    const ci = {
        Project: class { constructor(options) { Object.assign(this, options); } },
        upload({project, version: uploaded}) {
            location = project.projectPath;
            assert.equal(uploaded, version);
            assert.equal(project.appid, appid);
            assert.equal(JSON.parse(fs.readFileSync(path.join(location,'project.config.json'))).appid, appid);
            assert.deepEqual(fs.readdirSync(location).sort(), ['miniprogram','project.config.json']);
        }
    };
    await upload(ci, files, appid, '/not-a-real-key');
    assert.ok(location && !fs.existsSync(location));
    fs.writeFileSync(path.join(dir,'unexpected.txt'), 'QA');
    execFileSync('zip', ['-q', archive, 'unexpected.txt'], {cwd:dir});
    assert.throws(() => readPackage(archive, appid, sites));
});
