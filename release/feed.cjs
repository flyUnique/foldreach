#!/usr/bin/env node
'use strict';

// The private key arrives on stdin only. The output is an offline directory, never an upload.
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const {filenameFor, verifyFeed, feedURL} = require('./update.cjs');
const {version, build} = require('./version.json');

function publicPin(key) {
    const pub = key.type === 'private' ? crypto.createPublicKey(key) : key;
    if (pub.asymmetricKeyType !== 'ed25519') throw Error('An Ed25519 key is required');
    return Buffer.from(pub.export({format: 'jwk'}).x, 'base64url').toString('base64');
}

function signManifest(manifest, key) {
    const payload = Buffer.from(JSON.stringify(manifest));
    return Buffer.from(JSON.stringify({
        payload: payload.toString('base64'),
        signature: crypto.sign(null, payload, key).toString('base64')
    }) + '\n');
}

async function measure(file) {
    const stat = await fs.promises.lstat(file);
    if (!stat.isFile() || stat.size < 1 || stat.size > 1024 * 1024 * 1024) throw Error('Invalid artifact');
    const hash = crypto.createHash('sha256');
    for await (const data of fs.createReadStream(file)) hash.update(data);
    return {size: stat.size, sha256: hash.digest('hex')};
}

async function verify(config, directory) {
    const file = path.join(directory, path.basename(feedURL(config.url).pathname));
    const feed = verifyFeed(await fs.promises.readFile(file), config.publicKey);
    if (feed.version !== version || feed.build !== build) throw Error('Wrong release version or build');
    for (const artifact of feed.artifacts) {
        const observed = await measure(path.join(directory, artifact.filename));
        if (observed.size !== artifact.size || observed.sha256 !== artifact.sha256) throw Error('Wrong package digest');
    }
    console.log('PASS signed feed', feed.version, feed.build, feed.artifacts.length, 'artifact(s)');
}

async function sign(config, output, files, key) {
    if (!files.length || files.length > 5 || config.publicKey !== publicPin(key)) {
        throw Error('Check the package list and pinned update key');
    }
    const manifestName = path.basename(feedURL(config.url).pathname);
    const targets = [['darwin','universal'], ['win32','arm64'], ['win32','x64'], ['linux','x64'], ['linux','arm64']];
    if (fs.existsSync(output)) throw Error('Choose a fresh output directory');
    const stage = await fs.promises.mkdtemp(path.resolve(output) + '.tmp-');
    try {
        const artifacts = [];
        for (const source of files) {
            const filename = path.basename(source);
            const target = targets.find(([platform, arch]) => filenameFor(version, platform, arch) === filename);
            if (!target || !(await fs.promises.lstat(source)).isFile()) throw Error('Unexpected package name or type');
            const [platform, arch] = target;
            const file = path.join(stage, filename);
            await fs.promises.copyFile(source, file, fs.constants.COPYFILE_EXCL);
            artifacts.push({platform, arch, filename, ...await measure(file)});
        }
        const issuedAt = Math.floor(Date.now()/1000);
        const manifest = {schema: 1, product: 'Foldreach', channel: 'stable', version, build,
            issuedAt, expiresAt: issuedAt + 14 * 86400, artifacts};
        await fs.promises.writeFile(path.join(stage, manifestName), signManifest(manifest, key), {flag: 'wx'});
        await verify(config, stage);
        await fs.promises.rename(stage, output);
    } finally {
        await fs.promises.rm(stage, {recursive: true, force: true});
    }
}

async function main([operation, first, second, ...files]) {
    if (operation === 'config' && first && second && files.length === 1) {
        const pem = fs.readFileSync(second, 'utf8');
        if (!pem.startsWith('-----BEGIN PUBLIC KEY-----')) throw Error('Expected a public PEM file');
        const config = {url: feedURL(first).href, publicKey: publicPin(crypto.createPublicKey(pem))};
        fs.writeFileSync(files[0], JSON.stringify(config, null, 4) + '\n', {flag: 'wx'});
    } else if (operation === 'sign' && first && second && files.length && !process.stdin.isTTY) {
        const config = JSON.parse(fs.readFileSync(first));
        const data = fs.readFileSync(0);
        try {
            await sign(config, second, files, crypto.createPrivateKey(data));
        } finally {
            data.fill(0);
        }
    } else if (operation === 'verify' && first && second && !files.length) {
        await verify(JSON.parse(fs.readFileSync(first)), second);
    } else {
        throw Error('Usage: config URL PUBLIC.pem CONFIG | sign CONFIG NEW_DIRECTORY FILE... < PRIVATE.pem | verify CONFIG DIRECTORY');
    }
}

if (require.main === module) main(process.argv.slice(2)).catch(error => {
    console.error('Feed operation failed:', error.message);
    process.exitCode = 1;
});
module.exports = {publicPin, signManifest};
