'use strict';
const assert = require('node:assert/strict');
const {test} = require('node:test');
const {execFileSync} = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const https = require('node:https');
const os = require('node:os');
const path = require('node:path');
const tls = require('node:tls');
const {createUpdater, filenameFor, verifyFeed} = require('../update.cjs');
const {publicPin, signManifest} = require('../feed.cjs');
const release = require('../version.json');
const keys = crypto.generateKeyPairSync('ed25519');
const pin = publicPin(keys.publicKey);
const content = crypto.randomBytes(153600);
const targets = [['darwin', 'universal'], ['win32', 'x64'], ['win32', 'arm64'], ['linux', 'x64'], ['linux', 'arm64']];
const installed = {version: '0.3.9', build: 3};
const now = Math.floor(Date.now()/1000);

function manifest(version = '0.4.0', build = 4, data = content) {
    return {schema: 1, product: 'Foldreach', channel: 'stable', version, build, issuedAt: now, expiresAt: now + 1000,
        artifacts: targets.map(([platform, arch]) => ({
            platform, arch, filename: filenameFor(version, platform, arch), size: data.length,
            sha256: crypto.createHash('sha256').update(data).digest('hex')
        }))};
}
function sign(feed) { return signManifest(feed, keys.privateKey); }
function temporary(t) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'foldreach-update-'));
    t.after(() => fs.rmSync(root, {recursive: true, force: true}));
    return root;
}

test('empty build config disables all traffic, malformed pins and untrusted URL forms are rejected', async () => {
    const updater = createUpdater(installed);
    assert.equal(updater.enabled, false);
    await assert.rejects(updater.check());
    await assert.rejects(updater.download({}));
    const config = {...installed, directory: os.tmpdir(), url: 'https://updates.example.org/stable.json', publicKey: pin};
    assert.equal(createUpdater(config).enabled, true);
    for (const url of ['http://example.org/stable.json', 'file:///tmp/stable.json',
        'https://a:b@example.org/feed.json', config.url+'#x', config.url+'?token=0',
        'https://example.org/../feed.json', 'https://example.org/%2f/feed.json']) {
        assert.throws(() => createUpdater({...config, url}));
    }
    for (const publicKey of ['', 'x', pin + ' ', Buffer.alloc(32).toString('base64')]) {
        assert.throws(() => createUpdater({...config, publicKey}));
    }
});

test('the signature covers exact payload bytes and fails closed for altered or malformed records', () => {
    const original = manifest();
    const signed = sign(original);
    assert.deepEqual(verifyFeed(signed, pin), original);
    assert.throws(() => verifyFeed(signed, publicPin(crypto.generateKeyPairSync('ed25519').publicKey)));
    const changed = JSON.parse(signed);
    changed.payload = Buffer.from(JSON.stringify({...original, build: 999})).toString('base64');
    assert.throws(() => verifyFeed(Buffer.from(JSON.stringify(changed)), pin));
    assert.throws(() => verifyFeed(Buffer.concat([signed, Buffer.alloc(65536, 32)]), pin));
    assert.throws(() => verifyFeed(Buffer.from('{}'), pin));
    for (const patch of [
        {product: 'Other'}, {schema: 2}, {channel: 'nightly'}, {version: '01.4.0'}, {version: '999.0.0'},
        {build: 0}, {build: true}, {build: 2100000001}, {issuedAt: now + 301}, {expiresAt: now},
        {expiresAt: now + 31*86400 + 1}, {artifacts: []}, {artifacts: [original.artifacts[0], original.artifacts[0]]}
    ]) assert.throws(() => verifyFeed(sign({...original, ...patch}), pin, now));
    for (const patch of [
        {filename: '../file.exe'}, {filename: 'https://attacker.invalid/payload'}, {platform: 'android'},
        {arch: 'x64'}, {sha256: 'c'.repeat(63)}, {size: -1}, {size: 2**30 + 1}
    ]) assert.throws(() => verifyFeed(sign({...original, artifacts: [{...original.artifacts[0], ...patch}]}), pin, now));
});

test('CLI writes an offline feed only with the matching pin and validates all published bytes', t => {
    const dir = temporary(t);
    const source = path.join(dir, filenameFor(release.version, 'linux', 'arm64'));
    const config = path.join(dir, 'config.json'), pub = path.join(dir, 'public.pem'), output = path.join(dir, 'site');
    fs.writeFileSync(pub, keys.publicKey.export({type:'spki', format:'pem'}));
    fs.writeFileSync(source, content);
    const cli = (args, key) => execFileSync(process.execPath, [require.resolve('../feed.cjs'), ...args],
        {input: key?.export({type: 'pkcs8', format: 'pem'}), stdio: 'pipe'});
    cli(['config', 'https://updates.example.org/feed/stable.json', pub, config]);
    const issue = ['sign', config, output, source];
    assert.throws(() => cli(issue, crypto.generateKeyPairSync('ed25519').privateKey));
    assert(!fs.existsSync(output));
    cli(issue, keys.privateKey);
    const verify = ['verify', config, output];
    cli(verify);
    assert.equal(verifyFeed(fs.readFileSync(path.join(output, 'stable.json')), pin).build, release.build);
    assert.throws(() => cli(issue, keys.privateKey));
    fs.writeFileSync(path.join(output, path.basename(source)), 'truncated');
    assert.throws(() => cli(verify));
});

test('real loopback HTTPS with a process-local test certificate', async t => {
    const root = temporary(t);
    const cert = path.join(root, 'test.crt');
    const key = path.join(root, 'test.key');
    execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1',
        '-days', '1', '-addext', 'subjectAltName=IP:127.0.0.1', '-out', cert, '-keyout', key], {stdio: 'pipe'});
    let feed, artifact;
    const calls = [];
    const server = https.createServer({key: fs.readFileSync(key), cert: fs.readFileSync(cert)}, (req, res) => {
        calls.push(req.url);
        if (req.url === '/feed/stable.json') feed(res);
        else artifact(res);
    });
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    t.after(() => new Promise(resolve => server.close(resolve)));
    const url = 'https://127.0.0.1:' + server.address().port + '/feed/stable.json';
    const client = (name, local = installed) => createUpdater({...local, url, publicKey: pin, directory: path.join(root, name)});
    const set = payload => { feed = res => res.end(sign(payload)); artifact = res => res.end(content); };
    set(manifest());
    await assert.rejects(client('untrusted').check(), /self[ -]signed/i);
    assert.deepEqual(calls, []);
    const previous = tls.getCACertificates();
    tls.setDefaultCACertificates([fs.readFileSync(cert, 'utf8')]);
    t.after(() => tls.setDefaultCACertificates(previous));

    const fixture = process.env.FOLDREACH_UPDATE_FIXTURE;
    if (fixture) {
        await t.test('stream an actual local package over HTTPS and compare bytes', async () => {
            const app = client('fixture');
            const details = manifest(release.version, release.build, fs.readFileSync(fixture));
            feed = res => res.end(sign(details));
            artifact = res => fs.createReadStream(fixture).pipe(res);
            const file = await app.download(await app.check());
            assert.equal(fs.statSync(file).size, fs.statSync(fixture).size);
            execFileSync('cmp', [fixture, file]);
            calls.length = 0;
            set(manifest());
        });
    }
    await t.test('only an exact, current offer can download and no payload is executed', async () => {
        const app = client('success');
        const offer = await app.check();
        assert(Object.isFrozen(offer));
        assert.deepEqual(calls, ['/feed/stable.json']);
        await assert.rejects(app.download({...offer}));
        assert.equal(calls.length, 1);
        const file = await app.download(offer);
        assert.equal(calls[1], '/feed/' + offer.filename);
        assert.deepEqual(fs.readFileSync(file), content);
        assert.equal(fs.statSync(file).mode & 0o777, 0o600);
        await assert.rejects(app.download(offer));
        const current = client('same', {version:'0.4.0',build:4});
        assert.equal(await current.check(), null);
        const old = await app.check();
        await app.check();
        await assert.rejects(app.download(old));
    });
    await t.test('expiry, replay after restart, downgrades and changed same-version bytes are refused', async () => {
        const app = client('replay');
        set(manifest('0.10.0',10));
        const first = await app.check();
        for (const record of [manifest('0.4.0',4), manifest('0.10.1',10), manifest('0.10.0',11),
            manifest('0.10.0',10,Buffer.from('altered')), manifest('0.2.0',2)]) {
            set(record);
            await assert.rejects(client('replay').check());
        }
        set(manifest('0.11.0',11));
        await client('replay').check();
        await assert.rejects(app.download(first));
        fs.writeFileSync(path.join(root,'replay/highest.json'), 'null');
        await assert.rejects(app.check());
        set({...manifest(), expiresAt: now});
        await assert.rejects(client('expired').check());
    });
    await t.test('HTTP errors, redirects, forged feeds and overlong responses produce no offer', async () => {
        const app = client('network');
        for (const handler of [
            res => res.writeHead(302, {location: url}).end(), res => res.writeHead(500).end(),
            res => res.writeHead(200, {'content-encoding':'gzip'}).end(sign(manifest())),
            res => res.end(Buffer.alloc(65537, 32)), res => res.end('{"payload":"unsigned"}')
        ]) {
            feed = handler;
            const count = calls.length;
            await assert.rejects(app.check());
            assert.equal(calls.length, count + 1);
        }
    });
    await t.test('package digest, size, connection loss, cancellation and temporary file cleanup', async () => {
        const app = client('corrupt');
        set(manifest());
        for (const handler of [
            res => res.end(Buffer.alloc(content.length)), res => res.end(content.subarray(1)),
            res => res.writeHead(302, {location: url}).end(), res => res.destroy(),
            res => { res.write(content); res.end('extra'); }
        ]) {
            artifact = handler;
            await assert.rejects(app.download(await app.check()));
            assert.deepEqual(fs.readdirSync(path.join(root,'corrupt')), ['highest.json']);
        }
        const run = new AbortController();
        artifact = res => { res.write(content.subarray(0, 300)); setImmediate(() => run.abort()); };
        const downloading = app.download(await app.check(), {signal: run.signal});
        await assert.rejects(app.check());
        await assert.rejects(downloading);
        assert.deepEqual(fs.readdirSync(path.join(root,'corrupt')), ['highest.json']);
    });
});
