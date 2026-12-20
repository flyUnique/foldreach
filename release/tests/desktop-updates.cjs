'use strict';
// A locally signed, ephemeral feed in a disposable, disconnected Linux test container.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const {execFileSync, spawn} = require('node:child_process');
const {once} = require('node:events');
const fs = require('node:fs');
const https = require('node:https');
const os = require('node:os');
const path = require('node:path');
const {setTimeout: delay} = require('node:timers/promises');
const {chromium} = require('/playwright');
const {publicPin, signManifest} = require('../feed.cjs');
const {filenameFor} = require('../update.cjs');
const {version, build} = require('../version.json');

const app = '/opt/foldreach/foldreach';
const config = '/opt/foldreach/resources/app/update-config.json';
const input = '/current.deb';
const file = filenameFor(version,'linux',process.arch);
const digest = target => execFileSync('sha256sum', [target], {encoding:'utf8'}).slice(0,64);

async function exercise() {
    assert.ok(fs.existsSync('/.dockerenv') && process.getuid()!==0);
    assert.deepEqual(Object.keys(os.networkInterfaces()), ['lo']);
    const work = fs.mkdtempSync('/tmp/desktop-update-');
    const profile = path.join(work,'profile');
    const folder = path.join(profile,'updates');
    const cert = path.join(work,'test.crt');
    const key = path.join(work,'test.key');
    execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-subj','/CN=127.0.0.1',
        '-days','1','-addext','subjectAltName=IP:127.0.0.1','-out',cert,'-keyout',key],{stdio:'pipe'});
    const signing = crypto.generateKeyPairSync('ed25519');
    const issuedAt = Math.floor(Date.now()/1000);
    const item = {platform:'linux',arch:process.arch,filename:file,size:fs.statSync(input).size,sha256:digest(input)};
    const feed = {product:'Foldreach',schema:1,channel:'stable',version,build,issuedAt,expiresAt:issuedAt+600,artifacts:[item]};
    const normal = signManifest(feed, signing.privateKey);
    const foreign = signManifest(feed, crypto.generateKeyPairSync('ed25519').privateKey);
    let current = foreign;
    let truncated = true;
    const requests = [];
    const server = https.createServer({cert:fs.readFileSync(cert),key:fs.readFileSync(key)},(req,res)=>{
        requests.push(req.url);
        assert.equal(req.method, 'GET');
        assert.equal(req.headers.cookie, undefined);
        assert.equal(req.headers.authorization, undefined);
        if(req.url==='/stable.json') res.end(current);
        else if(req.url==='/'+file && truncated) res.end('short test response');
        else if(req.url==='/'+file) fs.createReadStream(input).pipe(res);
        else res.writeHead(404).end();
    });
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    const url = 'https://127.0.0.1:'+server.address().port+'/stable.json';
    fs.writeFileSync(config, JSON.stringify({url,publicKey:publicPin(signing.publicKey)}));
    const env = {...process.env,HOME:work,NODE_EXTRA_CA_CERTS:cert};
    delete env.ELECTRON_RUN_AS_NODE;
    const child = spawn('xvfb-run',['-a',app,'--no-sandbox','--disable-gpu','--remote-debugging-port=9493',
        '--remote-debugging-address=127.0.0.1','--user-data-dir='+profile],{env,stdio:'ignore',detached:true});
    let browser;
    try {
        const endpoint = 'http://127.0.0.1:9493';
        for (let i=0;i<200;i++) {
            if (child.exitCode!==null) throw Error('Desktop exited during startup: '+child.exitCode);
            if(await fetch(endpoint+'/json/version').then(res=>res.ok,()=>false)) break;
            await delay(100);
        }
        browser = await chromium.connectOverCDP(endpoint);
        const context = browser.contexts()[0];
        const page = context.pages()[0] || await context.waitForEvent('page');
        page.setDefaultTimeout(18000);
        const btn = name=>page.getByRole('button',{name,exact:true});
        const download = page.getByRole('button',{name:/^下载 /});
        await btn('设置').click();
        await btn('检查更新').waitFor();
        assert.deepEqual(requests,[]);
        await btn('检查更新').click();
        await page.getByText('更新不可用或校验失败',{exact:false}).waitFor();
        assert.equal(await download.count(),0);
        assert.deepEqual(requests,['/stable.json']);
        console.log('PASS invalid signature hidden, no automatic update requests');
        current=normal;
        await btn('检查更新').click();
        await download.waitFor();
        assert.deepEqual(requests,['/stable.json','/stable.json']);
        assert.equal(JSON.parse(fs.readFileSync(path.join(folder,'highest.json'))).sha256,item.sha256);
        await download.click();
        await page.getByText('更新不可用或校验失败',{exact:false}).waitFor();
        assert.deepEqual(fs.readdirSync(folder),['highest.json']);
        assert.equal(await download.count(),0);
        console.log('PASS download requires a local click, damaged file removed');
        truncated=false;
        await btn('检查更新').click();
        await download.click();
        await page.getByText('下载完成，已验证签名和文件摘要',{exact:false}).waitFor({timeout:60000});
        const paths = fs.readdirSync(folder).filter(name=>name.startsWith('package-'));
        assert.equal(paths.length,1);
        const result = path.join(folder,paths[0],file);
        assert.equal(fs.statSync(result).mode & 0o777,0o600);
        assert.equal(digest(result),item.sha256);
        assert.deepEqual(requests.slice(2),['/'+file,'/stable.json','/'+file]);
        assert.equal(await download.count(),0);
        assert.equal(child.exitCode,null);
        console.log('PASS installed desktop',process.arch,'verified full HTTPS package in a private folder, no auto-install');
    } finally {
        if(browser) await browser.close();
        if(child.exitCode===null) process.kill(-child.pid,'SIGTERM');
        server.closeAllConnections();
        server.close();
    }
}

exercise().catch(error=>{ console.error(error); process.exitCode=1; });
