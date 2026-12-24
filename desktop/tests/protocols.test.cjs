'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const { available, endpoint, launchNative, probeNative, validPort } = require('../src/protocols.cjs');

test('protocol availability only exposes fixed system clients', () => {
    const find = name => ({
        'mstsc.exe': 'C:/Windows/System32/mstsc.exe',
        xfreerdp: '/usr/bin/xfreerdp',
        vncviewer: '/usr/bin/vncviewer',
        'vncviewer.exe': 'C:/Program Files/TigerVNC/vncviewer.exe',
        open: '/usr/bin/open'
    }[name]);
    assert.deepEqual(available('win32', {}, find), { rdp: 'Windows RDP', vnc: 'VNC' });
    assert.deepEqual(available('linux', {}, find), { rdp: 'Windows RDP', vnc: 'VNC' });
    assert.deepEqual(available('darwin', {}, find), {
        rdp: 'Windows RDP', vnc: 'VNC', screenSharing: 'Apple 屏幕共享'
    });
    assert.deepEqual(available('android', {}, find), {});
});

test('macOS bundled FreeRDP is preferred in a development shell', async () => {
    const app = '/tmp/Foldreach.app/Contents/Helpers/mfreerdp.app';
    const executable = `${app}/Contents/MacOS/MacFreeRDP`;
    const find = name => name === executable ? executable : name === 'open' ? '/usr/bin/open' : undefined;
    assert.deepEqual(available('darwin', { FOLDREACH_FREERDP_APP: app }, find), {
        rdp: 'Windows RDP', vnc: 'VNC', screenSharing: 'Apple 屏幕共享'
    });
    const events = new EventEmitter();
    events.unref = () => {};
    let invocation;
    await launchNative({
        platform: 'darwin', protocol: 'rdp', host: '192.168.50.8', port: 3389,
        env: { FOLDREACH_FREERDP_APP: app }, find,
        spawn: (command, args, options) => {
            invocation = { command, args, options };
            process.nextTick(() => events.emit('spawn'));
            return events;
        }
    });
    assert.equal(invocation.command, executable);
    assert.deepEqual(invocation.args, ['/v:192.168.50.8:3389']);
    assert.equal(invocation.options.cwd, app);
});

test('macOS Microsoft RDP handler receives an URI without credentials', async () => {
    const events = new EventEmitter();
    events.unref = () => {};
    let invocation;
    await launchNative({
        platform: 'darwin', protocol: 'rdp', host: '10.20.30.40', port: 3390,
        env: { FOLDREACH_RDP_HANDLER: '1' },
        find: name => name === 'open' ? '/usr/bin/open' : undefined,
        spawn: (command, args) => {
            invocation = { command, args };
            process.nextTick(() => events.emit('spawn'));
            return events;
        }
    });
    assert.equal(invocation.command, '/usr/bin/open');
    assert.deepEqual(invocation.args, ['rdp://full%20address=s%3A10.20.30.40%3A3390']);
    assert.equal(invocation.args.some(value => /pass|user|cred/i.test(value)), false);
});

test('native endpoint rejects public addresses, unknown protocols and invalid ports', () => {
    assert.deepEqual(endpoint('rdp', '192.168.50.8', 3389), {
        protocol: 'rdp', host: '192.168.50.8', port: 3389
    });
    assert.equal(validPort(1), true);
    assert.equal(validPort(65535), true);
    for (const value of [0, 65536, 3389.5, '3389']) assert.equal(validPort(value), false);
    for (const args of [
        ['rdp', '8.8.8.8', 3389], ['ssh', '192.168.50.8', 22], ['vnc', '192.168.50.8', 0]
    ]) assert.throws(() => endpoint(...args), /invalid/);
});

test('launch passes only endpoint arguments and never credentials', async () => {
    const events = new EventEmitter();
    events.unref = () => {};
    let invocation;
    const result = launchNative({
        platform: 'win32', protocol: 'rdp', host: '192.168.50.8', port: 3389,
        find: name => name === 'mstsc.exe' ? 'C:/Windows/System32/mstsc.exe' : undefined,
        spawn: (command, args, options) => {
            invocation = { command, args, options };
            process.nextTick(() => events.emit('spawn'));
            return events;
        }
    });
    assert.deepEqual(await result, { protocol: 'rdp', port: 3389 });
    assert.equal(invocation.command, 'C:/Windows/System32/mstsc.exe');
    assert.deepEqual(invocation.args, ['/v:192.168.50.8:3389', '/prompt']);
    assert.equal(invocation.options.detached, true);
    assert.equal(invocation.options.stdio, 'ignore');
    assert.equal(invocation.args.some(value => /pass|user|cred/i.test(value)), false);
});

test('Linux VNC clients receive a bounded URI or display endpoint', async () => {
    const events = new EventEmitter();
    events.unref = () => {};
    let args;
    const result = launchNative({
        platform: 'linux', protocol: 'vnc', host: '10.20.30.40', port: 5901,
        find: name => name === 'gvncviewer' ? '/usr/bin/gvncviewer' : undefined,
        spawn: (_command, values) => { args = values; process.nextTick(() => events.emit('spawn')); return events; }
    });
    await result;
    assert.deepEqual(args, ['vnc://10.20.30.40:5901']);
});

test('macOS Screen Sharing uses the system vnc URL handler', async () => {
    const events = new EventEmitter();
    events.unref = () => {};
    let args;
    await launchNative({
        platform: 'darwin', protocol: 'screenSharing', host: '192.168.50.8', port: 5900,
        find: name => name === 'open' ? '/usr/bin/open' : undefined,
        spawn: (_command, values) => { args = values; process.nextTick(() => events.emit('spawn')); return events; }
    });
    assert.deepEqual(args, ['vnc://192.168.50.8:5900']);
});

test('RDP waits for a valid X.224 confirm after the client sends its request', async () => {
    const socket = new EventEmitter();
    let closed = false;
    socket.destroy = () => { closed = true; };
    socket.write = bytes => {
        assert.equal(bytes.toString('hex'),'030000130ee000000000000100080003000000');
        socket.emit('data',Buffer.from([3,0]));
        socket.emit('data',Buffer.from([0,11,6,0xd0,0,0,0,0,0]));
    };
    const connect = (_,ready) => { process.nextTick(ready); return socket; };
    assert.equal(await probeNative({protocol:'rdp',host:'192.168.50.8',port:3389,connect}),true);
    assert.ok(closed);
    socket.write = () => socket.emit('data',Buffer.from([3,0,0,11,6,0,0]));
    await assert.rejects(probeNative({protocol:'rdp',host:'192.168.50.8',port:3389,connect}),/invalid/);
});

test('a silent service times out and releases its socket', async () => {
    const socket = new EventEmitter();
    let closed = false;
    socket.destroy = () => { closed = true; };
    await assert.rejects(probeNative({protocol:'vnc',host:'192.168.50.8',port:5900,
        connect:()=>socket,timeout:5}),/timeout/);
    assert.ok(closed);
});

test('banner probes tolerate a split TCP greeting', async () => {
    const socket = new EventEmitter();
    socket.destroy = () => {};
    const connect = () => {
        process.nextTick(() => {
            socket.emit('data', Buffer.from('RF'));
            socket.emit('data', Buffer.from('B 003.008\n'));
        });
        return socket;
    };
    assert.equal(await probeNative({protocol:'vnc',host:'192.168.50.8',port:5900,connect}), true);
});

test('banner probes reject a service speaking an unrelated protocol', async () => {
    const socket = new EventEmitter();
    socket.destroy = () => {};
    const connect = () => {
        process.nextTick(() => socket.emit('data', Buffer.from('SSH-2.0-test\n')));
        return socket;
    };
    await assert.rejects(probeNative({protocol:'vnc',host:'192.168.50.8',port:5900,connect}), /invalid/);
});
