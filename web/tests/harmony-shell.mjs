// Desktop conformance fixture. Compile the actual ArkTS bridge and serve the release HAP's client.
// Substitute only system kits and the ArkWeb renderer. No HarmonyOS device privileges are requested.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { X509Certificate } from 'node:crypto';
import { once } from 'node:events';
import net from 'node:net';
import tls from 'node:tls';
import path from 'node:path';
import ts from 'typescript';

const root = path.join(import.meta.dirname,'../..');
const ets = path.join(root,'harmonyos/entry/src/main/ets');
const hap = path.join(root,'dist/harmonyos/Foldreach-0.5.2-unsigned.hap');
const asset = name => execFileSync('unzip',['-p',hap,name],{maxBuffer:2**21});
const bundle = name => asset('resources/rawfile/client/'+name);

function moduleFor(name, kits) {
    if (kits[name]) return kits[name];
    const file = path.resolve(ets,name+(name.endsWith('Policy') || name.endsWith('SaveJob') ? '.ts' : '.ets'));
    assert.ok(file.startsWith(ets+'/'));
    const script = ts.transpileModule(readFileSync(file,'utf8'),{
        compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2022}
    }).outputText;
    const exports = {};
    const load = key => moduleFor(key.startsWith('.') ? path.join(path.dirname(name),key) : key,kits);
    new Function('exports','require','canIUse',script)(exports,load,() => true);
    return exports;
}

function fakeStorage() {
    let record;
    class Predicates {
        equalTo(name,value) { this[name] = value; return this; }
    }
    const store = {
        async executeSql(sql) { assert.match(sql,/CREATE TABLE IF NOT EXISTS books/); },
        async querySql() {
            const current = record;
            return {rowCount:current ? 1 : 0, goToFirstRow:()=>!!current,
                getString:()=>current.body, getLong:()=>current.rev, close() {}};
        },
        async insert(_,next) { if (record) throw Error('duplicate'); record = next; return next.id; },
        async update(data,query) {
            if (query.id !== 1 || record?.rev !== query.rev) return 0;
            record = {id:1,...data};
            return 1;
        },
        async close() {}
    };
    return {SecurityLevel:{S3:3},RdbPredicates:Predicates, async getRdbStore(_,opts) {
        assert.ok(opts.encrypt && !opts.allowRebuild && opts.securityLevel === 3);
        return store;
    }};
}

function networkKit(port,ca) {
    class Socket {
        events = new Map();
        constructor(secure) { this.secure = secure; }
        on(topic,fn) { this.events.set(topic,fn); }
        off(topic) { this.events.delete(topic); }
        async bind({address}) { assert.equal(address,'0.0.0.0'); }
        async setExtraOptions({socketTimeout}) { this.timeout = socketTimeout; }
        async connect({address,secureOptions,skipRemoteValidation}) {
            if (this.secure) {
                assert.equal(address.port,46173);
                assert.deepEqual(secureOptions.protocols,['TLSv1.3']);
                assert.equal(skipRemoteValidation,false);
                assert.equal(this.timeout,8);
                this.stream = tls.connect({host:'127.0.0.1',port:46173,servername:'desk.example.org',
                    minVersion:'TLSv1.3',ca:new X509Certificate(readFileSync(ca)).toString()});
            } else {
                assert.deepEqual(address,{address:'10.4.1.2',family:1,port:46172});
                this.stream = net.connect(port(),'127.0.0.1');
            }
            this.stream.on('error',() => this.events.get('error')?.());
            this.stream.on('close',() => this.events.get('close')?.());
            this.stream.on('data',data => this.events.get('message')?.({message:Uint8Array.from(data).buffer}));
            await once(this.stream,this.secure ? 'secureConnect' : 'connect');
        }
        async getRemoteCertificate() {
            return {encodingFormat:1,data:this.stream.getPeerCertificate().raw};
        }
        async send(data) { this.stream.write(Buffer.from(this.secure ? data : data.data)); }
        async close() { this.stream?.destroy(); }
    }
    const network={
        async bindSocket(sock) { assert.ok(sock instanceof Socket); },
        async getAddressesByName(host) { assert.equal(host,'desk.example.org'); return [{family:1,address:'127.0.0.1'}]; }
    };
    return {
        connection:{
            getDefaultNetSync:()=>network, getAllNetsSync:()=>[network],
            getConnectionPropertiesSync:()=>({linkAddresses:[{address:{address:'10.4.1.3'},prefixLength:24}]})
        },
        socket:{Protocol:{TLSv13:'TLSv1.3'}, constructTLSSocketInstance:()=>new Socket(true),
            constructTCPSocketInstance:()=>new Socket(false)}
    };
}

export async function harmonyShell(page,port,ca) {
    const manifest = JSON.parse(asset('module.json'));
    assert.equal(manifest.app.debug,false);
    assert.deepEqual(manifest.module.requestPermissions.map(p=>p.name).sort(),
        ['ohos.permission.GET_NETWORK_INFO','ohos.permission.INTERNET']);
    let code = '';
    let saved, name, committed=false;
    const fileKit = {
        picker:{
            DocumentSaveOptions:class {},
            DocumentViewPicker:class {
                async save(opts) {
                    assert.equal(opts.newFileNames.length,1);
                    name=opts.newFileNames[0];
                    return ['file://fixture/selected-by-user'];
                }
            }
        },
        fileIo:{
            OpenMode:{READ_ONLY:0,WRITE_ONLY:2,NOFOLLOW:4},
            async open(uri,mode) {
                if (mode===4 && uri.startsWith('/fixture/')) throw Error('no legacy book');
                assert.equal(uri,'file://fixture/selected-by-user');
                assert.equal(mode,2);
                return {fd:101};
            },
            async stat(fd) {assert.equal(fd,101);return {size:0};},
            async write(fd,bytes) {
                assert.equal(fd,101);
                saved=Buffer.from(new Uint8Array(bytes));
                return saved.length;
            },
            async fsync(fd) {assert.equal(fd,101);committed=true;},
            async truncate() {saved=undefined;},
            async close(file) {assert.equal(file.fd,101);}
        }
    };
    const kits = {
        '@kit.AbilityKit':{},
        '@kit.InputKit':{KeyCode:{},Button:{},Axis:{}},
        '@kit.ArkUI':{},
        '@kit.CoreFileKit':fileKit,
        '@kit.ArkData':{relationalStore:fakeStorage()},
        '@kit.ArkTS':{util:{
            Base64Helper:class {
                encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
                decodeSync(text) { return Uint8Array.from(Buffer.from(text,'base64')); }
            },
            TextDecoder,
            TextEncoder:class { encodeInto(text) { return new TextEncoder().encode(text); } }
        }},
        '@kit.BasicServicesKit':{deviceInfo:{deviceType:'phone',sdkApiVersion:25},
            power:{isActive:()=>true,isScreenOn:async()=>true},screenLock:{isScreenLocked:async()=>false}},
        '@kit.DeviceCertificateKit':{cert:{EncodingFormat:{FORMAT_DER:1}}},
        '@kit.NetworkKit':networkKit(port,ca),
        '@kit.ScanKit':{scanCore:{ScanType:{QR_CODE:1}},scanBarcode:{async startScanForResult() {
            assert.ok(code);
            const answer = code;
            code = '';
            return {originalValue:answer};
        }}}
    };
    const {Bridge,HOME,ROOT} = moduleFor('Bridge',kits);
    const assets = new Map();
    for (const [file,mime] of [['index.html','text/html; charset=utf-8'],['app.js','application/javascript'],
        ['app.css','text/css'],['icon.png','image/png']]) {
        const body = bundle(file);
        assert.ok(body.equals(readFileSync(path.join(root,'web/build',file))),'Stale HAP, rebuild it first');
        assets.set(ROOT+file,{contentType:mime,body});
    }
    await page.route('**/*',route => {
        const data = assets.get(route.request().url());
        return data ? route.fulfill(data) : route.abort();
    });
    const bridge = new Bridge({filesDir:'/fixture'},{
        getUrl:()=>page.url(),
        runJavaScript:async source => {
            const match = /^window\.foldreachReceive\('([A-Za-z0-9+/=]+)'\)$/.exec(source);
            if (!match) throw Error('Unexpected script');
            return page.evaluate(value=>window.foldreachReceive(value),match[1]);
        }
    });
    await page.exposeFunction('submitToNative',payload=>bridge.postMessage(payload));
    await page.addInitScript(() => { window.FoldreachNative={postMessage:payload=>window.submitToNative(payload)}; });
    return {url:HOME, verifySave:()=>{
        assert.equal(name,'互通测试.bin');
        assert.ok(committed && saved?.equals(Buffer.alloc(283010,91)));
        saved.fill(0);
        saved=undefined;
    }, scan:value=>{code=value;}, foreground:active=>bridge.foreground(active), close:()=>bridge.destroy()};
}
