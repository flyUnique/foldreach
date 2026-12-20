import { concat, ensure, fields, json, random, utf8 } from './protocol';

export interface Recovery {
    format: 'foldreach-recovery-1';
    seed: string;
    peers: unknown[];
}
const magic = utf8('FRBK01');
const headerSize = magic.length+16+12;
const overhead = headerSize+16;
export const maxBackupBytes = 1048576+overhead;

async function keyFor(password:string,salt:Uint8Array<ArrayBuffer>) {
    ensure(password.trim().length >= 12 && password.length <= 256 && crypto.subtle,'backup');
    const encoded = utf8(password);
    try {
        const secret = await crypto.subtle.importKey('raw',encoded,'PBKDF2',false,['deriveKey']);
        return await crypto.subtle.deriveKey({name:'PBKDF2',salt,hash:'SHA-256',iterations:600000},
            secret,{name:'AES-GCM',length:256},false,['encrypt','decrypt']);
    } finally { encoded.fill(0); }
}

/** Fixed-cost, authenticated envelope. Never include inbound permissions, activity, MACs or service credentials. */
export async function sealRecovery(record:Recovery,password:string):Promise<Uint8Array<ArrayBuffer>> {
    const salt = random(16), iv = random(12);
    const header = concat(magic,salt,iv);
    const key = await keyFor(password,salt);
    const clear = utf8(JSON.stringify(record));
    try {
        ensure(clear.length+overhead <= maxBackupBytes,'backup');
        const sealed = await crypto.subtle.encrypt({name:'AES-GCM',iv,additionalData:header},key,clear);
        return concat(header,new Uint8Array(sealed));
    } finally { clear.fill(0); }
}

/** Only authenticated data reaches the book decoder. Caller must still verify the destination is unused. */
export async function openRecovery(bytes:Uint8Array,password:string):Promise<Recovery> {
    ensure(bytes.length > overhead && bytes.length <= maxBackupBytes &&
        magic.every((v,i) => bytes[i]===v),'backup');
    const header = bytes.slice(0,headerSize);
    const key = await keyFor(password,header.slice(magic.length,magic.length+16));
    const buffer = await crypto.subtle.decrypt({name:'AES-GCM',iv:header.slice(-12),additionalData:header},
        key,bytes.slice(headerSize));
    const clear = new Uint8Array(buffer);
    try {
        const {format,seed,peers} = fields(json(clear));
        ensure(format === 'foldreach-recovery-1' && typeof seed === 'string' && Array.isArray(peers),'backup');
        return {format,seed,peers};
    } finally { clear.fill(0); }
}
