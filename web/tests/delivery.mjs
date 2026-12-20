// Exercise only the offline, script-free delivery page. No request can leave the test context.
import assert from 'node:assert/strict';
import { mkdir, readFile, stat } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { launch } from './support.mjs';

const root = path.resolve(import.meta.dirname, '../..');
const dist = path.join(root, 'dist');
const screenshots = path.join(root, '.build/cross');
const url = pathToFileURL(path.join(dist, 'index.html')).href;
const manifest = (await readFile(path.join(dist, 'SHA256SUMS'), 'utf8')).trimEnd().split('\n');
const artifacts = manifest.map(line => line.slice(66));
assert.equal(artifacts.length, 32);
await mkdir(screenshots, {recursive:true});
const browser = await launch();
try {
    for (const [width,height,theme,large] of [[1280,920,'light',false],[390,844,'dark',false],[320,640,'light',true]]) {
        const page = await browser.newPage({viewport:{width,height},colorScheme:theme,offline:true});
        const errors = [];
        page.on('request', request => { if (request.url()!==url) errors.push('external request'); });
        page.on('pageerror', () => errors.push('error'));
        await page.goto(url);
        assert.equal(await page.locator('script').count(),0);
        assert.equal(await page.getByRole('heading',{name:'连接自己的设备'}).count(),1);
        if (large) await page.evaluate(() => document.documentElement.style.fontSize='23px');
        const links = await page.locator('a').evaluateAll(list => list.map(a=>a.getAttribute('href')));
        const local = links.filter(name=>!name.startsWith('#'));
        assert.deepEqual(local.toSorted(),[...artifacts,'SHA256SUMS','START-HERE.md'].toSorted());
        for (const name of local) {
            assert.ok((await stat(path.join(dist,name))).isFile());
        }
        for (const name of links.filter(name=>name.startsWith('#'))) {
            assert.equal(await page.locator(name).count(),1);
        }
        assert.ok(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth));
        assert.ok(await page.locator('a').evaluateAll(list=>list.every(a=>a.getBoundingClientRect().right<=innerWidth)));
        assert.deepEqual(errors,[]);
        await page.screenshot({path:path.join(screenshots,'delivery-'+width+'.png'),animations:'disabled'});
        await page.close();
    }
    console.log('PASS offline delivery links, local resources, dark mode, 320px large type and desktop layout');
} finally {
    await browser.close();
}
