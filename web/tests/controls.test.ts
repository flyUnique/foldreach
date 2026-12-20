import test from 'node:test';
import assert from 'node:assert/strict';
import { keyEvent, point, splitText, transform } from '../src/core/controls';

test('clicks in letterboxing are ignored. Releases outside the desktop clamp to its edge',() => {
    const box = {width:400,height:400,left:20,top:80};
    assert.deepEqual(point(box,1920,1080,220,280,false),[0.5,0.5]);
    assert.equal(point(box,1920,1080,220,85,false),undefined);
    assert.deepEqual(point(box,1920,1080,220,85,true),[0.5,0]);
    assert.equal(point(box,1080,1920,25,280,false),undefined);
    assert.deepEqual(point(box,1080,1920,820,280,true),[1,0.5]);
});
test('matches macOS physical key codes and allowed modifier bits', () => {
    assert.deepEqual(keyEvent({code:'KeyA',ctrlKey:true,shiftKey:true,altKey:false,metaKey:false},true),
        {key:{_0:0,_1:true,_2:0x60000}});
    assert.equal(keyEvent({code:'MediaPlayPause'},true),undefined);
    assert.deepEqual(keyEvent({code:'Enter'},false),{key:{_0:36,_1:false,_2:0}});
});
test('IME chunks never split a surrogate pair',() => {
    const value = 'A'.repeat(63) + '🙂你好';
    assert.deepEqual(splitText(value),['A'.repeat(63),'🙂你好']);
    assert.deepEqual(splitText(''),[]);
});

test('two finger zoom stays on the selected desktop point and clamps to the visible screen',() => {
    const box = {width:400,height:260,left:0,top:10};
    const base = {x:0,y:0,zoom:1};
    const first = {x:100,y:140,span:80};
    const view = transform(box,1920,1080,base,first,{...first,span:160});
    assert.deepEqual(view,{x:100,y:0,zoom:2});
    const scaled = {width:800,height:520,left:-100,top:-120};
    assert.deepEqual(point(scaled,1920,1080,100,140,false),[.25,.5]);
    assert.deepEqual(transform(box,1920,1080,base,first,{x:9999,y:-400,span:160}),
        {x:200,y:-95,zoom:2});
    assert.deepEqual(transform(box,1920,1080,view,{...first,span:160},{...first,span:20}),base);
    assert.equal(transform(box,1920,1080,base,first,{...first,span:2000}).zoom,5);
    assert.deepEqual(transform(box,1920,1080,base,{...first,span:0},first),base);
});
