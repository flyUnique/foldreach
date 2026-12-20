import { b64, bufferView, ensure } from '../core/protocol';
import { maxFile, safeFilename } from '../core/transfer';
import { invoke, isNative, ticket } from './bridge';

type Action=(op:string,args:Record<string,unknown>,timeout?:number)=>Promise<boolean>;
const unit=192*1024;

/** Only the native document picker selects a destination. The bridge accepts no local path. */
export async function writeNative(name:string,data:Uint8Array,call:Action=invoke,signal?:AbortSignal) {
    ensure(safeFilename(name) && data.length>0 && data.length<=maxFile);
    const fileID=ticket();
    const active=()=>ensure(!signal?.aborted,'closed');
    try {
        active();
        if(!await call('saveStart',{fileID,name,size:data.length},120000)) return false;
        for(let offset=0;offset<data.length;offset+=unit) {
            active();
            ensure(await call('saveChunk',{fileID,offset,data:b64(data.subarray(offset,offset+unit))}),'storage');
        }
        active();
        return await call('saveFinish',{fileID},180000);
    } catch(error) {
        await call('saveCancel',{fileID}).catch(()=>false);
        throw error;
    }
}

export async function saveAs(name:string,data:Uint8Array,signal?:AbortSignal) {
    ensure(!signal?.aborted && safeFilename(name) && data.length>0 && data.length<=maxFile);
    if(isNative()) return writeNative(name,data,invoke,signal);
    const file=new File([bufferView(data)],name,{type:'application/octet-stream'});
    if(navigator.canShare?.({files:[file]}) && /Android|iPhone|iPad/.test(navigator.userAgent)) {
        try { await navigator.share({files:[file]});return true; }
        catch(error) { if(error instanceof DOMException && error.name==='AbortError') return false; }
    }
    const anchor=document.createElement('a');
    ensure('download' in anchor,'unsupported');
    const url=URL.createObjectURL(file);
    try {
        anchor.href=url;
        anchor.download=name;
        anchor.rel='noopener';
        document.body.appendChild(anchor);
        anchor.click();
        return true;
    } finally { anchor.remove();setTimeout(()=>URL.revokeObjectURL(url),30000); }
}

export async function readFile(file:File,limit:number) {
    ensure(safeFilename(file.name) && file.size>0 && file.size<=limit);
    const bytes=new Uint8Array(await file.arrayBuffer());
    ensure(bytes.length===file.size);
    return bytes;
}
