'use strict';
const fs = require('node:fs');
const path = require('node:path');
const {randomBytes} = require('node:crypto');

function requireValid(value) { if (!value) throw new Error('storage'); }
function parse(text) {
    requireValid(typeof text === 'string' && text.length <= 1048576);
    const book = JSON.parse(text);
    requireValid((book.version === 1 || book.version === 2) && Number.isSafeInteger(book.revision) && book.revision > 0 &&
        typeof book.seed === 'string' && Buffer.from(book.seed,'base64').length === 32 && Array.isArray(book.peers));
    requireValid(Buffer.from(book.seed,'base64').toString('base64')===book.seed && typeof book.paused==='boolean' &&
        (book.version===1 || Array.isArray(book.history)));
    return book;
}

// safeStorage is backed by DPAPI on Windows. On Linux a locked keyring cannot silently reset an existing book.
class BookStore {
    constructor(base,secure) {
        this.secure = secure;
        this.dir = path.join(base,'devices');
        this.file = path.join(this.dir,'book.fr');
    }
    check() {
        fs.mkdirSync(this.dir,{recursive:true,mode:0o700});
        const info = fs.lstatSync(this.dir);
        requireValid(info.isDirectory() && !info.isSymbolicLink());
        if (process.platform !== 'win32') {
            requireValid(info.uid === process.getuid());
            fs.chmodSync(this.dir,0o700);
        }
    }
    read() {
        this.check();
        const stat = fs.lstatSync(this.file,{throwIfNoEntry:false});
        if (!stat) return null;
        requireValid(stat.isFile() && stat.nlink === 1 && stat.size > 6 && stat.size <= 2097152);
        if (process.platform !== 'win32') {
            requireValid(stat.uid === process.getuid());
            fs.chmodSync(this.file,0o600);
        }
        const record = fs.readFileSync(this.file);
        let clear;
        const version = record.subarray(0,6).toString('ascii');
        if (version === 'FRD1E:') clear = this.secure.decryptString(record.subarray(6));
        else if (version === 'FRD1P:' && process.platform === 'linux') clear = record.subarray(6).toString('utf8');
        else throw new Error('storage');
        parse(clear);
        return clear;
    }
    write(text,previous) {
        const old = this.read();
        const before=old===null?null:parse(old),after=parse(text);
        requireValid((before?.revision??0) === previous && after.revision === previous+1);
        requireValid(!before || after.version>=before.version);
        if(before && before.seed!==after.seed) {
            requireValid(previous===1 && before.peers.length===0 && !before.history?.length &&
                after.version===2 && after.paused && after.history.length===0 &&
                after.peers.every(peer=>peer && typeof peer.key==='string' &&
                    Object.keys(peer).every(key=>['key','route','name','group'].includes(key))));
        }
        const secure = this.secure.isEncryptionAvailable() &&
            (process.platform !== 'linux' || !['basic_text','unknown'].includes(this.secure.getSelectedStorageBackend()));
        requireValid(secure || process.platform === 'linux');
        if (!secure && old) requireValid(fs.readFileSync(this.file).subarray(0,6).toString() === 'FRD1P:');
        const body = secure ? Buffer.concat([Buffer.from('FRD1E:'),this.secure.encryptString(text)]) : Buffer.from('FRD1P:'+text);
        const next = path.join(this.dir,randomBytes(16).toString('hex')+'.new');
        const file = fs.openSync(next,'wx',0o600);
        try {
            try {
                fs.writeFileSync(file,body);
                fs.fsyncSync(file);
            } finally { fs.closeSync(file); }
            fs.renameSync(next,this.file);
        } finally { fs.rmSync(next,{force:true}); }
    }
}
module.exports = {BookStore};
