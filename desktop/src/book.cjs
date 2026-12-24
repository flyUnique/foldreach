'use strict';
const fs = require('node:fs');
const path = require('node:path');
const {randomBytes} = require('node:crypto');
const {DatabaseSync} = require('node:sqlite');

function requireValid(value) { if (!value) throw new Error('storage'); }
function parse(text) {
    requireValid(typeof text === 'string' && text.length <= 1048576);
    const book = JSON.parse(text);
    requireValid((book.version === 1 || book.version === 2) && Number.isSafeInteger(book.revision) && book.revision > 0 &&
        typeof book.seed === 'string' && Buffer.from(book.seed,'base64').length === 32 && Array.isArray(book.peers));
    requireValid(Buffer.from(book.seed,'base64').toString('base64')===book.seed && typeof book.paused==='boolean' &&
        (book.version===1 || Array.isArray(book.history)) &&
        [book.nativeHosts,book.connectedHosts].every(list=>list===undefined || (Array.isArray(list) && list.length<=100)));
    return book;
}

// safeStorage is backed by DPAPI on Windows and the desktop keyring on macOS/Linux.
// The encrypted payload is kept inside SQLite. Linux without a usable keyring keeps
// the existing private fallback policy and never downgrades an encrypted database.
class BookStore {
    constructor(base,secure) {
        this.secure = secure;
        this.dir = path.join(base,'devices');
        this.file = path.join(this.dir,'book.db');
        this.legacyFile = path.join(this.dir,'book.fr');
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
    secureBody(text) {
        const secure = this.secure.isEncryptionAvailable() &&
            (process.platform !== 'linux' || !['basic_text','unknown'].includes(this.secure.getSelectedStorageBackend()));
        requireValid(secure || process.platform === 'linux');
        const body = secure ? Buffer.concat([Buffer.from('FRD1E:'),this.secure.encryptString(text)]) : Buffer.from('FRD1P:'+text);
        return {body,secure};
    }
    clearBody(record) {
        const body = Buffer.isBuffer(record) ? record : Buffer.from(record);
        requireValid(body.length > 6 && body.length <= 2097152);
        const version = body.subarray(0,6).toString('ascii');
        if (version === 'FRD1E:') return this.secure.decryptString(body.subarray(6));
        if (version === 'FRD1P:' && process.platform === 'linux') return body.subarray(6).toString('utf8');
        throw new Error('storage');
    }
    open(create=true) {
        this.check();
        if (!create && !fs.existsSync(this.file)) throw new Error('storage');
        const db = new DatabaseSync(this.file);
        db.exec('PRAGMA busy_timeout=2000; PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS device_book (id INTEGER PRIMARY KEY CHECK(id=1), version INTEGER NOT NULL, revision INTEGER NOT NULL, body BLOB NOT NULL);');
        if (process.platform !== 'win32') fs.chmodSync(this.file,0o600);
        return db;
    }
    readLegacy() {
        const stat = fs.lstatSync(this.legacyFile,{throwIfNoEntry:false});
        if (!stat) return null;
        requireValid(stat.isFile() && stat.nlink === 1 && stat.size > 6 && stat.size <= 2097152);
        if (process.platform !== 'win32') {
            requireValid(stat.uid === process.getuid());
            fs.chmodSync(this.legacyFile,0o600);
        }
        const clear = this.clearBody(fs.readFileSync(this.legacyFile));
        parse(clear);
        return clear;
    }
    readDatabase() {
        const db = this.open(false);
        try {
            const row = db.prepare('SELECT version, revision, body FROM device_book WHERE id=1').get();
            requireValid(row && row.version === 1 && Number.isSafeInteger(row.revision) && row.revision > 0);
            const clear = this.clearBody(row.body);
            requireValid(parse(clear).revision === row.revision);
            return clear;
        } finally { db.close(); }
    }
    read() {
        this.check();
        if (fs.existsSync(this.file)) return this.readDatabase();
        const legacy = this.readLegacy();
        if (legacy === null) return null;
        this.writeDatabase(legacy,parse(legacy).revision,false);
        return legacy;
    }
    write(text,previous) {
        const after = parse(text);
        requireValid(after.revision === previous + 1);
        const old = this.read();
        const before = old === null ? null : parse(old);
        requireValid(!before || after.version >= before.version);
        if (before && before.seed !== after.seed) {
            requireValid(previous === 1 && before.peers.length === 0 && !before.history?.length &&
                !before.nativeHosts?.length && !after.nativeHosts?.length && !before.connectedHosts?.length && !after.connectedHosts?.length &&
                after.version === 2 && after.paused && after.history.length === 0 &&
                after.peers.every(peer => peer && typeof peer.key === 'string' &&
                    Object.keys(peer).every(key => ['key','route','name','group'].includes(key))));
        }
        this.writeDatabase(text,previous,true);
    }
    writeDatabase(text,previous,checkPrevious) {
        const after = parse(text);
        const {body,secure} = this.secureBody(text);
        const db = this.open(true);
        try {
            db.exec('BEGIN IMMEDIATE');
            const row = db.prepare('SELECT revision, body FROM device_book WHERE id=1').get();
            const current = row ? row.revision : 0;
            if (!secure && row && Buffer.from(row.body).subarray(0,6).toString('ascii') === 'FRD1E:') throw new Error('storage');
            if (checkPrevious && (current !== previous || after.revision !== previous + 1)) throw new Error('storage');
            if (!checkPrevious && row && row.revision !== after.revision) throw new Error('storage');
            db.prepare('INSERT INTO device_book(id,version,revision,body) VALUES(1,1,?,?) ON CONFLICT(id) DO UPDATE SET version=excluded.version,revision=excluded.revision,body=excluded.body').run(after.revision,body);
            db.exec('COMMIT');
        } catch (error) {
            try { db.exec('ROLLBACK'); } catch (_) {}
            throw error;
        } finally { db.close(); }
    }
    rollbackToLegacy() {
        const legacy = this.readLegacy();
        requireValid(legacy !== null);
        this.check();
        if (fs.existsSync(this.file)) fs.renameSync(this.file,path.join(this.dir,`prior-${randomBytes(16).toString('hex')}.db`));
        this.writeDatabase(legacy,parse(legacy).revision,false);
        return legacy;
    }
}
module.exports = {BookStore,parse};
