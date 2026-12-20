import assert from 'node:assert/strict';
import test from 'node:test';
import { writeNative } from '../src/platform/files';

test('picker cancellation and a failed chunk both clear the staging area',async()=>{
    const ops:string[]=[];
    const partial=async (op:string)=>{
        ops.push(op);
        if(op==='saveChunk') throw Error();
        return true;
    };
    await assert.rejects(writeNative('report.pdf',new Uint8Array(300000),partial));
    assert.deepEqual(ops,['saveStart','saveChunk','saveCancel']);
    ops.length=0;
    const ok=await writeNative('report.pdf',new Uint8Array(4),async op=>{ops.push(op);return false;});
    assert.equal(ok,false);
    assert.deepEqual(ops,['saveStart']);
    await assert.rejects(writeNative('..',new Uint8Array(1),partial));
    assert.deepEqual(ops,['saveStart']);
});
test('native bridge chunks have the exact size and offsets and retain no path from a peer',async()=>{
    const source=new Uint8Array(500003); source[500002]=3;
    const received:Uint8Array[]=[];
    const ids=new Set<string>();
    const ok=await writeNative('试验.txt',source,async(op,args)=>{
        ids.add(String(args.fileID));
        if(op==='saveChunk'){
            assert.equal(args.offset,received.reduce((n,x)=>n+x.length,0));
            const data=Buffer.from(String(args.data),'base64');
            assert.ok(data.length<=192*1024);
            received.push(data);
        }
        return true;
    });
    assert.ok(ok && ids.size===1 && received.length>1);
    assert.deepEqual(Buffer.concat(received),Buffer.from(source));
});
