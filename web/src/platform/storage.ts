import { Store } from '../core/book';
import { Fault, ensure, random, utf8 } from '../core/protocol';
import { invoke, isNative } from './bridge';

type RecordData = { version: 1; key: CryptoKey; nonce: Uint8Array<ArrayBuffer>; ciphertext: ArrayBuffer; revision: number };
const scope = utf8('foldreach/web/book/1');

function request<T>(job: IDBRequest<T>): Promise<T> {
    return new Promise((resolve,reject) => {
        job.onsuccess = () => resolve(job.result);
        job.onerror = () => reject(new Fault('storage'));
    });
}

/** Browser credentials stay bound to the trusted origin. No pairing data in cookies or URLs. */
class BrowserStore implements Store {
    private db!: IDBDatabase;
    private key?: CryptoKey;
    private revision = 0;
    async read(): Promise<string | null> {
        if (!this.db) {
            const open = indexedDB.open('foldreach.identity',1);
            open.onupgradeneeded = () => open.result.createObjectStore('books');
            this.db = await request(open);
            this.db.onversionchange = () => this.db.close();
        }
        const record = await request<RecordData | undefined>(this.db.transaction('books').objectStore('books').get('current'));
        if (record === undefined) return null;
        ensure(record.version === 1 && record.key.extractable === false && record.nonce.length === 12,'storage');
        const clear = await crypto.subtle.decrypt({name:'AES-GCM',iv:record.nonce,additionalData:scope},record.key,record.ciphertext);
        const text = new TextDecoder().decode(clear);
        ensure(JSON.parse(text).revision === record.revision,'storage');
        this.key = record.key;
        this.revision = record.revision;
        return text;
    }

    async write(text: string, previous: number): Promise<void> {
        ensure(this.revision === previous,'storage');
        const nonce = random(12);
        const key = this.key ?? await crypto.subtle.generateKey({name:'AES-GCM',length:256},false,['encrypt','decrypt']);
        const ciphertext = await crypto.subtle.encrypt({name:'AES-GCM',iv:nonce,additionalData:scope},key,utf8(text));
        const revision = previous + 1;
        await new Promise<void>((resolve,reject) => {
            const tx = this.db.transaction('books','readwrite');
            const books = tx.objectStore('books');
            const get = books.get('current');
            get.onsuccess = () => {
                if (previous === 0 ? get.result !== undefined : get.result?.revision !== previous) {
                    tx.abort();
                    return;
                }
                books.put({version:1,key,nonce,ciphertext,revision},'current');
            };
            tx.oncomplete = () => resolve();
            tx.onabort = tx.onerror = () => reject(new Fault('storage'));
        });
        this.key = key;
        this.revision = revision;
    }
}

export function deviceStore(): Store {
    if (!isNative()) return new BrowserStore();
    return {
        read: () => invoke<string|null>('readBook'),
        write: (book,previous) => invoke<void>('writeBook',{book,previous})
    };
}
