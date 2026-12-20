'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn: defaultSpawn } = require('node:child_process');
const { lan } = require('./network.cjs');

const labels = Object.freeze({
    rdp: 'Windows RDP',
    vnc: 'VNC',
    screenSharing: 'Apple 屏幕共享'
});

function ensure(value) {
    if (!value) throw Error('invalid');
}

function validPort(value) {
    return Number.isInteger(value) && value >= 1 && value <= 65535;
}

function executable(name, env = process.env) {
    if (typeof name !== 'string' || !name || name.includes('\0')) return;
    const candidates = [];
    if (path.isAbsolute(name)) candidates.push(name);
    else {
        if (process.platform === 'win32' && !path.extname(name)) candidates.push(name + '.exe');
        candidates.push(name);
        for (const folder of String(env.PATH || '').split(path.delimiter).filter(Boolean)) {
            candidates.push(path.join(folder, name));
            if (process.platform === 'win32' && !path.extname(name)) candidates.push(path.join(folder, name + '.exe'));
        }
        if (process.platform === 'win32' && env.SystemRoot) candidates.push(path.join(env.SystemRoot, 'System32', name));
    }
    for (const candidate of candidates) {
        try {
            const stat = fs.statSync(candidate);
            if (stat.isFile() && (process.platform === 'win32' || (stat.mode & 0o111))) return candidate;
        } catch { /* Keep looking through the fixed candidate list. */ }
    }
}

function commandCandidates(platform, protocol) {
    if (platform === 'win32') {
        if (protocol === 'rdp') return ['mstsc.exe'];
        if (protocol === 'vnc') return ['tvnviewer.exe', 'vncviewer.exe'];
    }
    if (platform === 'linux') {
        if (protocol === 'rdp') return ['xfreerdp', 'wlfreerdp'];
        if (protocol === 'vnc') return ['vncviewer', 'gvncviewer', 'remmina'];
    }
    if (platform === 'darwin' && ['screenSharing', 'vnc'].includes(protocol)) return ['open'];
    return [];
}

function selectCommand(platform, protocol, env = process.env, find = executable) {
    for (const name of commandCandidates(platform, protocol)) {
        const command = find(name, env);
        if (command) return { name, command };
    }
    return;
}

/**
 * Return the system protocol clients available to this controller.
 * Detection never starts a process and does not inspect passwords or device data.
 */
function available(platform = process.platform, env = process.env, find = executable) {
    const result = {};
    for (const protocol of Object.keys(labels)) {
        if (selectCommand(platform, protocol, env, find)) result[protocol] = labels[protocol];
    }
    return result;
}

function endpoint(protocol, host, port) {
    ensure(['rdp', 'vnc', 'screenSharing'].includes(protocol));
    ensure(typeof host === 'string' && lan(host));
    ensure(validPort(port));
    return { protocol, host, port };
}

function commandLine(protocol, selected, host, port) {
    const name = selected.name.toLowerCase();
    const address = `${host}:${port}`;
    if (protocol === 'rdp') {
        if (name === 'mstsc.exe') return [selected.command, ['/v:' + address, '/prompt']];
        return [selected.command, ['/v:' + address]];
    }
    if (protocol === 'screenSharing') return [selected.command, ['vnc://' + address]];
    const uri = `vnc://${address}`;
    if (name === 'open') return [selected.command, [uri]];
    if (name === 'gvncviewer' || name === 'remmina') return [selected.command, name === 'remmina' ? ['--connect', uri] : [uri]];
    return [selected.command, [`${host}::${port}`]];
}

/**
 * Launch one user-selected system client.
 * No credentials are accepted or placed in argv. The operating system client owns
 * its credential prompt and certificate policy. The returned object contains only
 * the selected protocol and port.
 */
function launchNative({ platform = process.platform, protocol, host, port, env = process.env,
    find = executable, spawn = defaultSpawn } = {}) {
    const target = endpoint(protocol, host, port);
    const selected = selectCommand(platform, protocol, env, find);
    ensure(selected);
    const [command, args] = commandLine(protocol, selected, host, port);
    return new Promise((resolve, reject) => {
        let child;
        try {
            child = spawn(command, args, { detached: true, stdio: 'ignore', windowsHide: true });
        } catch { reject(Error('unavailable')); return; }
        if (!child || typeof child.once !== 'function') { reject(Error('unavailable')); return; }
        const failed = () => reject(Error('unavailable'));
        child.once('error', failed);
        child.once('spawn', () => {
            child.removeListener('error', failed);
            if (typeof child.unref === 'function') child.unref();
            resolve({ protocol: target.protocol, port: target.port });
        });
    });
}

/**
 * Probe a local protocol endpoint before launching a client. This is a bounded
 * banner check only and never attempts authentication.
 */
function probeNative({ protocol, host, port, connect, timeout = 2000 } = {}) {
    const target = endpoint(protocol, host, port);
    const dial = connect || ((options, callback) => {
        const net = require('node:net');
        return net.createConnection(options, callback);
    });
    return new Promise((resolve, reject) => {
        let settled = false;
        const finish = (error, value) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            if (error) reject(error); else resolve(value);
        };
        const timer = setTimeout(() => finish(Error('timeout')), timeout);
        let socket;
        try {
            socket = dial({ host: target.host, port: target.port, family: 4 }, () => {});
        } catch { finish(Error('unavailable')); return; }
        const chunks = [];
        const minimum = target.protocol === 'rdp' ? 2 : 4;
        socket.on('data', data => {
            chunks.push(data);
            const first = Buffer.concat(chunks);
            if (first.length < minimum) return;
            const valid = target.protocol === 'rdp'
                ? first.length >= 2 && first[0] === 3 && first[1] === 0
                : first.subarray(0, 4).toString('ascii') === 'RFB ';
            try { socket.destroy(); } catch {}
            finish(valid ? undefined : Error('invalid'), valid);
        });
        socket.once('error', () => finish(Error('unavailable')));
        socket.once('close', () => { if (!settled) finish(Error('closed')); });
    });
}

module.exports = { labels, available, endpoint, launchNative, probeNative, validPort };
