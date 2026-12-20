'use strict';

// This module belongs to the main process. Only a trusted build config can select the feed and key.
const crypto = require('node:crypto');
const fs = require('node:fs/promises');
const https = require('node:https');
const path = require('node:path');
const {TextDecoder} = require('node:util');

const maxFeed = 64 * 1024;
const maxPackage = 1024 * 1024 * 1024;
const sha256 = /^[a-f0-9]{64}$/;
const now = () => Math.floor(Date.now() / 1000);

function requireValid(value) {
    if (!value) throw new Error('Invalid Foldreach update');
}

function decode64(text, length) {
    requireValid(typeof text === 'string');
    const data = Buffer.from(text, 'base64');
    requireValid(data.toString('base64') === text && (!length || data.length === length));
    return data;
}

function parse(data) {
    return JSON.parse(new TextDecoder('utf-8', {fatal: true}).decode(data));
}

function versionParts({version, build}) {
    requireValid(typeof version === 'string' && /^(0|[1-9]\d{0,4})(\.(0|[1-9]\d{0,4})){2}$/.test(version));
    const parts = version.split('.').map(Number);
    requireValid(parts[0] <= 255 && parts[1] <= 255 && parts[2] <= 65535);
    requireValid(Number.isInteger(build) && build > 0 && build <= 2100000000);
    return parts;
}

// A supported upgrade increases both counters. Re-signing may extend expiry, never replace a build.
function isNewer(candidate, floor) {
    const previous = versionParts(floor);
    const order = versionParts(candidate).map((n, i) => n - previous[i]).find(Boolean) || 0;
    requireValid(order > 0 ? candidate.build > floor.build : order === 0 && candidate.build === floor.build);
    return order > 0;
}

function filenameFor(version, platform, arch) {
    if (platform === 'darwin' && arch === 'universal') return 'Foldreach-' + version + '-macOS.zip';
    requireValid(arch === 'x64' || arch === 'arm64');
    if (platform === 'win32') return 'Foldreach-' + version + '-windows-' + arch + '.msi';
    requireValid(platform === 'linux');
    return 'foldreach_' + version + '_' + (arch === 'x64' ? 'amd64' : 'arm64') + '.deb';
}

function checkTime({issuedAt, expiresAt}, time) {
    requireValid(Number.isSafeInteger(issuedAt) && issuedAt > 0 && issuedAt <= time + 300 &&
        Number.isSafeInteger(expiresAt) && expiresAt > time && expiresAt > issuedAt &&
        expiresAt - issuedAt <= 31 * 86400);
}

function readPublicKey(publicKey) {
    const raw = decode64(publicKey, 32);
    requireValid(!raw.equals(Buffer.alloc(32)));
    // RFC 8410 SubjectPublicKeyInfo header for a raw Ed25519 key.
    return crypto.createPublicKey({format: 'der', type: 'spki',
        key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), raw])});
}

function verifyFeed(bytes, publicKey, time = now()) {
    requireValid(Buffer.isBuffer(bytes) && bytes.length <= maxFeed);
    const envelope = parse(bytes);
    const bytesToVerify = decode64(envelope.payload);
    requireValid(crypto.verify(null, bytesToVerify, readPublicKey(publicKey), decode64(envelope.signature, 64)));
    const feed = parse(bytesToVerify);
    requireValid(feed.schema === 1 && feed.product === 'Foldreach' && feed.channel === 'stable');
    checkTime(feed, time);
    versionParts(feed);
    requireValid(Array.isArray(feed.artifacts) && feed.artifacts.length > 0 && feed.artifacts.length <= 5);
    const seen = new Set();
    for (const item of feed.artifacts) {
        requireValid(item.filename === filenameFor(feed.version, item.platform, item.arch));
        requireValid(!seen.has(item.filename) && Number.isInteger(item.size) && item.size > 0 &&
            item.size <= maxPackage && typeof item.sha256 === 'string' && sha256.test(item.sha256));
        seen.add(item.filename);
    }
    return feed;
}

function feedURL(url) {
    requireValid(typeof url === 'string');
    const parsed = new URL(url);
    requireValid(parsed.protocol === 'https:' && !parsed.username && !parsed.password &&
        !parsed.search && !parsed.hash && parsed.href === url && /^\/(?:[a-zA-Z0-9_-]+\/)*[a-zA-Z0-9_-]+\.json$/.test(parsed.pathname));
    return parsed;
}

// Node https does not follow redirects. Never pass cookies, tokens, device IDs, or application data.
async function receive(url, limit, timeout, signal, consume) {
    const deadline = AbortSignal.timeout(timeout);
    const abort = signal ? AbortSignal.any([signal, deadline]) : deadline;
    const response = await new Promise((resolve, reject) => {
        https.get(url, {agent: false, minVersion: 'TLSv1.2', rejectUnauthorized: true, signal: abort,
            headers: {'accept-encoding': 'identity', 'cache-control': 'no-cache'}}, resolve).once('error', reject);
    });
    let size = 0;
    try {
        const length = response.headers['content-length'];
        requireValid(response.statusCode === 200 && (!length || Number(length) <= limit) &&
            (!response.headers['content-encoding'] || response.headers['content-encoding'] === 'identity'));
        for await (const block of response) {
            size += block.length;
            requireValid(size <= limit);
            await consume(block);
        }
        abort.throwIfAborted();
        requireValid(response.complete && (!length || size === Number(length)));
        return size;
    } finally {
        response.destroy();
    }
}

async function storeFloor(directory, candidate) {
    await fs.mkdir(directory, {mode: 0o700, recursive: true});
    const folder = await fs.lstat(directory);
    requireValid(folder.isDirectory() && (process.platform === 'win32' || (folder.mode & 0o077) === 0));
    const file = path.join(directory, 'highest.json');
    let previous;
    try {
        const stat = await fs.lstat(file);
        requireValid(stat.isFile() && stat.size <= 1024);
        previous = parse(await fs.readFile(file));
        requireValid(previous && typeof previous.sha256 === 'string' && sha256.test(previous.sha256));
    } catch (error) {
        if (error.code !== 'ENOENT') throw error;
    }
    if (previous && !isNewer(candidate, previous)) {
        requireValid(previous.sha256 === candidate.sha256);
        return;
    }
    const temporary = file + '.' + crypto.randomUUID();
    try {
        await fs.writeFile(temporary, JSON.stringify(candidate), {flag: 'wx', mode: 0o600, flush: true});
        await fs.rename(temporary, file);
    } finally {
        await fs.rm(temporary, {force: true});
    }
}

function createUpdater({url, publicKey, version, build, directory}) {
    const current = {version, build};
    versionParts(current);
    const enabled = url !== undefined || publicKey !== undefined;
    const feed = enabled && feedURL(url);
    if (enabled) {
        readPublicKey(publicKey);
        requireValid(path.isAbsolute(directory));
    }
    let pending;
    let busy = false;
    async function exclusive(operation) {
        requireValid(enabled && !busy);
        busy = true;
        try {
            return await operation();
        } finally {
            busy = false;
        }
    }
    return Object.freeze({
        enabled,
        check({signal} = {}) {
            return exclusive(async () => {
                pending = undefined;
                const chunks = [];
                await receive(feed, maxFeed, 20000, signal, block => chunks.push(block));
                const manifest = verifyFeed(Buffer.concat(chunks), publicKey);
                const arch = process.platform === 'darwin' ? 'universal' : process.arch;
                const item = manifest.artifacts.find(a => a.platform === process.platform && a.arch === arch);
                requireValid(item);
                const {version, build} = manifest;
                const floor = {version, build, sha256: item.sha256};
                const newer = isNewer(manifest, current);
                await storeFloor(directory, floor);
                if (!newer) return null;
                const offer = Object.freeze({version, build, size: item.size, filename: item.filename});
                pending = {offer, manifest, floor};
                return offer;
            });
        },
        // The main process keeps the exact offer until the user confirms. No renderer path/URL is accepted.
        download(offer, {signal} = {}) {
            return exclusive(async () => {
                requireValid(pending && pending.offer === offer);
                const {manifest, floor} = pending;
                pending = undefined;
                checkTime(manifest, now());
                await storeFloor(directory, floor);
                const folder = await fs.mkdtemp(path.join(directory, 'package-'));
                const partial = path.join(folder, '.partial');
                const output = path.join(folder, offer.filename);
                try {
                    const hash = crypto.createHash('sha256');
                    const handle = await fs.open(partial, 'wx', 0o600);
                    try {
                        const size = await receive(new URL(offer.filename, feed), offer.size, 600000, signal,
                            async block => { hash.update(block); await handle.writeFile(block); });
                        requireValid(size === offer.size && hash.digest('hex') === floor.sha256);
                        await handle.sync();
                    } finally {
                        await handle.close();
                    }
                    checkTime(manifest, now());
                    await storeFloor(directory, floor);
                    signal?.throwIfAborted();
                    await fs.rename(partial, output);
                    return output;
                } catch (error) {
                    await fs.rm(folder, {recursive: true, force: true});
                    throw error;
                }
            });
        }
    });
}

module.exports = {createUpdater, verifyFeed, filenameFor, feedURL};
