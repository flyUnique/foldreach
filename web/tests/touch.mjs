import { strict as assert } from 'node:assert';
import { setTimeout as delay } from 'node:timers/promises';
import { build } from 'esbuild';
import { launch } from './support.mjs';

const test = await build({bundle:true,write:false,platform:'browser',target:'es2022',stdin:{
    resolveDir:process.cwd(),contents:`
    import { bindTouch } from './src/platform/touch';
    import { bindControls } from './src/platform/controls';
    const screen = document.querySelector("video");
    const canvas = document.createElement("canvas");
    canvas.width=640;
    canvas.height=360;
    canvas.getContext("2d").fillRect(0,0,640,360);
    screen.srcObject=canvas.captureStream(10);
    window.events = [];
    const action = event => window.events.push(event);
    window.bind = control => {
        window.closeGesture?.();
        const other = control && bindControls(screen,action);
        const gesture = bindTouch(screen,control ? action : undefined,zoom => window.zoom=zoom);
        window.reset = gesture.reset;
        window.scale = gesture.scale;
        window.closeGesture = () => { gesture.close(); if(other) other(); };
    };`
}});
const browser = await launch();
try {
    const page = await browser.newPage({viewport:{width:390,height:780},hasTouch:true,isMobile:true});
    await page.setContent('<meta name="viewport" content="width=device-width,initial-scale=1"><div class="stage"><div class="view"><video autoplay muted playsinline tabindex="0"></video></div></div>');
    await page.addStyleTag({path:'build/app.css'});
    await page.addScriptTag({content:test.outputFiles[0].text});
    await page.waitForFunction(()=>document.querySelector('video').videoWidth === 640);
    await page.evaluate(()=>window.bind(true));
    await delay(60);
    const client=await page.context().newCDPSession(page);
    const touch=(type,...points) => client.send('Input.dispatchTouchEvent',{
        type,touchPoints:points.map(([x,y],index)=>({x,y,id:index+1}))});
    const events=()=>page.evaluate(()=>window.events.splice(0));
    const actions=async()=> (await events()).map(event=>event.pointer?._0||Object.keys(event)[0]);
    const tap=()=>page.touchscreen.tap(195,390);
    await tap();
    assert.deepEqual(await actions(),['leftDown','leftUp']);
    await page.touchscreen.tap(100,80);
    assert.deepEqual(await actions(),[]);
    await touch('touchStart',[195,390]);
    await delay(565);
    await touch('touchEnd');
    assert.deepEqual(await actions(),['rightDown','rightUp']);
    await touch('touchStart',[160,375]);
    await touch('touchMove',[200,400]);
    await touch('touchCancel');
    assert.deepEqual(await actions(),['leftDown','drag','leftUp']);
    await touch('touchStart',[145,355],[245,355]);
    await touch('touchMove',[145,402],[245,402]);
    await touch('touchEnd');
    const scroll=await actions();
    assert.ok(scroll.includes('scroll')&&!scroll.some(action=>action.endsWith('Down')));
    async function pinch() {
        await touch('touchStart',[145,390],[245,390]);
        await touch('touchMove',[85,390],[305,390]);
        await touch('touchEnd');
        assert.ok(Math.abs(await page.evaluate(()=>window.zoom)-2.2)<.01);
    }
    await pinch();
    assert.deepEqual(await actions(),[]);
    await page.touchscreen.tap(145,390);
    const zoomed=await events();
    assert.equal(zoomed.length,2);
    assert.ok(Math.abs(zoomed[0].pointer._1-(.5-50/(390*2.2)))<.01);
    await page.evaluate(()=>{window.reset(); window.bind(false);});
    await delay(60);
    await tap();
    await pinch();
    assert.deepEqual(await actions(),[]);
    await page.evaluate(()=>{window.reset();window.scale(0);});
    assert.ok(Math.abs(await page.evaluate(()=>window.zoom)-640/390)<.01);
    await page.evaluate(()=>window.scale(20));
    assert.equal(await page.evaluate(()=>window.zoom),5);
    await page.evaluate(()=>window.scale(.001));
    assert.equal(await page.evaluate(()=>window.zoom),1);
    assert.deepEqual(await actions(),[]);
    await page.evaluate(()=>{window.reset();window.bind(true);});
    await delay(60);
    await touch('touchStart',[190,375]);
    await page.evaluate(()=>window.closeGesture());
    await delay(550);
    await touch('touchEnd');
    assert.deepEqual(await actions(),[]);
    console.log('PASS touch click, long press, drag cancellation, two-finger scroll, zoom, view-only and teardown.');
} finally {
    await browser.close();
}
