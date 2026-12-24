'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn: defaultSpawn, spawnSync: defaultSpawnSync } = require('node:child_process');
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

function bundledFreeRDPCandidates(env = process.env) {
    const roots = [
        env.FOLDREACH_FREERDP_APP,
        env.FOLDREACH_RESOURCES_PATH && path.join(env.FOLDREACH_RESOURCES_PATH, 'mfreerdp.app'),
        typeof process.resourcesPath === 'string' && path.join(process.resourcesPath, 'mfreerdp.app'),
        typeof process.resourcesPath === 'string' && path.join(process.resourcesPath, 'helpers', 'mfreerdp.app'),
        path.join(__dirname, 'mfreerdp.app'),
        path.join(__dirname, 'helpers', 'mfreerdp.app'),
        path.join(__dirname, '..', 'mfreerdp.app')
    ].filter(Boolean);
    return [...new Set(roots)].map(app => ({
        app,
        executable: path.join(app, 'Contents', 'MacOS', 'MacFreeRDP')
    }));
}

function bundledFreeRDP(env = process.env, find = executable) {
    for (const candidate of bundledFreeRDPCandidates(env)) {
        if (find(candidate.executable, env)) {
            return { name: 'bundled-freerdp', command: candidate.executable, cwd: candidate.app };
        }
    }
}

function macOSRdpHandlerAvailable(env = process.env, spawnSync = defaultSpawnSync) {
    if (env.FOLDREACH_RDP_HANDLER === '1') return true;
    if (env.FOLDREACH_RDP_HANDLER === '0') return false;
    const home = env.HOME || '';
    const paths = [
        '/Applications/Microsoft Remote Desktop.app',
        '/Applications/Windows App.app',
        '/Applications/Microsoft Remote Desktop Beta.app',
        home && path.join(home, 'Applications', 'Microsoft Remote Desktop.app'),
        home && path.join(home, 'Applications', 'Windows App.app')
    ].filter(Boolean);
    if (paths.some(value => fs.existsSync(value))) return true;
    try {
        const result = spawnSync('/usr/bin/mdfind', [
            'kMDItemCFBundleIdentifier == "com.microsoft.rdc.macos" || ' +
            'kMDItemCFBundleIdentifier == "com.microsoft.rdc.macos.beta" || ' +
            'kMDItemCFBundleIdentifier == "com.microsoft.windowsapp"'
        ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
        return result && result.status === 0 && result.stdout.trim().length > 0;
    } catch {
        return false;
    }
}

function selectMacRdp(env = process.env, find = executable, spawnSync = defaultSpawnSync) {
    const bundled = bundledFreeRDP(env, find);
    if (bundled) return bundled;
    for (const name of ['xfreerdp', 'xfreerdp3']) {
        const command = find(name, env);
        if (command) return { name, command };
    }
    const open = find('/usr/bin/open', env) || find('open', env);
    // Keep the RDP entry available in development shells even when Launch
    // Services has not indexed the Microsoft client yet. `open` will return a
    // failure at click time when no handler exists, which the renderer turns
    // into a readable notice instead of hiding the connection choice.
    if (open) return {
        name: 'open-rdp-handler', command: open,
        detected: macOSRdpHandlerAvailable(env, spawnSync)
    };
}

function selectCommand(platform, protocol, env = process.env, find = executable) {
    if (platform === 'darwin' && protocol === 'rdp') return selectMacRdp(env, find);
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
        if (name === 'open-rdp-handler') return [selected.command, [`rdp://full%20address=s%3A${host}%3A${port}`]];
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
        const options = { detached: true, stdio: 'ignore', windowsHide: true };
        if (selected.cwd) options.cwd = selected.cwd;
        try {
            child = spawn(command, args, options);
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
 * check of a single user-selected service and never attempts authentication.
 */
function probeNative({ protocol, host, port, connect, timeout = 2000 } = {}) {
    const target = endpoint(protocol, host, port);
    const dial = connect || ((options, callback) => {
        const net = require('node:net');
        return net.createConnection(options, callback);
    });
    return new Promise((resolve, reject) => {
        let settled = false;
        let socket;
        const finish = (error, value) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            socket?.destroy();
            if (error) reject(error); else resolve(value);
        };
        const timer = setTimeout(() => finish(Error('timeout')), timeout);
        const rdp = target.protocol === 'rdp';
        try {
            socket = dial({ host: target.host, port: target.port, family: 4 }, () => {
                // RDP is client-first. Use the same X.224 connection request as ReachMesh.
                if (rdp && !settled) socket.write(Buffer.from('030000130ee000000000000100080003000000','hex'));
            });
        } catch { finish(Error('unavailable')); return; }
        const first = Buffer.alloc(rdp ? 7 : 4);
        let length = 0;
        socket.on('data', data => {
            if (settled) return;
            length += data.copy(first,length);
            if (length < first.length) return;
            const valid = rdp
                ? first[0]===3 && first[1]===0 && first[2]===0 && first[3]>=7 &&
                    (first[4]===6 || first[4]===14) && first[5]===0xd0
                : first.equals(Buffer.from('RFB '));
            finish(valid ? undefined : Error('invalid'), valid);
        });
        socket.once('error', () => finish(Error('unavailable')));
        socket.once('close', () => { if (!settled) finish(Error('closed')); });
    });
}

module.exports = { labels, available, endpoint, launchNative, probeNative, validPort };
