import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {once} from 'node:events';
import {mkdir} from 'node:fs/promises';
import path from 'node:path';
import {createInterface} from 'node:readline';
import {launch, button} from '../../web/tests/support.mjs';

const token = randomBytes(32).toString('hex');
const fixture = spawn('python3', ['-B', '-W', 'error', path.join(import.meta.dirname, 'panel.py')], {
    env:{PATH:process.env.PATH, ADMIN_TOKEN:token}, stdio:['pipe', 'pipe', 'inherit']
});
const closed = once(fixture, 'exit');
const lines = createInterface({input:fixture.stdout})[Symbol.asyncIterator]();
const site = (await lines.next()).value;
assert.match(site, /^http:\/\/127\.0\.0\.1:\d+$/);
const dir = process.argv[2];
if (dir) await mkdir(dir,{recursive:true});
const issues = [];
let browser;

async function open(options) {
    const page = await browser.newPage({locale:'zh-CN', ...options});
    page.setDefaultTimeout(5000);
    page.on('pageerror', err => issues.push(err.name));
    page.on('console', msg => {
        if (msg.type() === 'error' && !msg.text().includes('409 (Conflict)')) issues.push('console');
    });
    page.on('request', request => {
        if (!request.url().startsWith(site + '/') || request.url().includes(token)) issues.push('unexpected URL');
    });
    await page.goto(site);
    await page.getByRole('heading', {name:'控制中心', exact:true}).waitFor();
    return page;
}

async function signin(page) {
    await page.getByLabel('管理密钥').fill(token);
    await button(page, '进入控制中心').click();
    await page.getByRole('heading',{name:'设备对',exact:true}).waitFor();
    assert.equal(await page.evaluate(() => localStorage.length + sessionStorage.length), 0);
    assert.equal(await page.getByLabel('管理密钥').inputValue(), '');
}

async function check(page, name) {
    if (dir) await page.screenshot({path:path.join(dir,name + '.png'), animations:'disabled'});
    const overflow = await page.evaluate(() => {
        const targets = [document.documentElement, ...document.querySelectorAll('dialog[open]')];
        return targets.some(el => el.scrollWidth > el.clientWidth + 1);
    });
    assert.equal(overflow, false, name);
}

try {
    browser = await launch();
    const page = await open({viewport:{width:1340,height:860}});
    await check(page,'login');
    await signin(page);
    await page.getByText('还没有受管设备对').waitFor();
    await check(page,'empty');
    fixture.stdin.write('seed\n');
    assert.equal((await lines.next()).value,'ready');
    const pair = page.getByText('移动办公', {exact:true});
    await pair.waitFor();
    await check(page,'overview');
    await page.getByLabel('筛选分组').selectOption({label:'设计'});
    assert.equal(await page.getByText('版本验收', {exact:true}).count(),0);
    await page.getByLabel('搜索').fill('移动');
    await button(page, '管理').click();
    const dialog = page.getByRole('dialog');
    await dialog.waitFor();
    await check(page, 'edit');
    const literal = '移动 <b>演示</b>';
    await dialog.getByLabel('名称').fill(literal);
    await dialog.getByLabel('访问上限').selectOption('view');
    assert.ok(await button(dialog, '保存更改').isDisabled());
    await dialog.getByRole('checkbox').check();
    await button(dialog,'保存更改').click();
    await dialog.waitFor({state:'hidden'});
    await page.getByText(literal, {exact:true}).waitFor();
    await button(page, '运行状态').click();
    await page.getByText('west.example.org').waitFor();
    await check(page, 'nodes');
    await button(page, '操作记录').click();
    await page.locator('#list').getByText('更改访问上限', {exact:true}).first().waitFor();
    await check(page,'audit');
    await button(page,'设备').click();
    await page.getByText('设计工作站', {exact:true}).waitFor();
    await check(page,'devices');
    const mobile = await open({viewport:{width:390,height:844},isMobile:true,hasTouch:true});
    await signin(mobile);
    await mobile.getByText(literal,{exact:true}).waitFor();
    await check(mobile,'mobile');
    await mobile.setViewportSize({width:320,height:680});
    await mobile.emulateMedia({colorScheme:'dark'});
    await mobile.evaluate(() => document.documentElement.style.fontSize='22px');
    await check(mobile, 'large');
    await button(mobile,'管理').first().click();
    await check(mobile, 'large-edit');
    assert.ok(await button(mobile,'取消').evaluate(el => {
        const {top, bottom} = el.getBoundingClientRect();
        return top >= 0 && bottom <= innerHeight;
    }), 'dialog actions must remain visible with large type');
    const access = {Authorization:'Bearer ' + token};
    const {grants} = await (await fetch(site + '/api/status',{headers:access})).json();
    const target = grants.find(item => item.label === literal);
    const updated = await fetch(site + '/api/grants/' + target.id, {
        method:'PATCH',headers:{...access,'Content-Type':'application/json'},
        body:JSON.stringify({revision:target.revision,cap:'blocked'})
    });
    assert.ok(updated.ok);
    await button(mobile,'保存更改').click();
    await mobile.getByText(/记录已被其他管理员修改/).waitFor();
    await button(mobile,'取消').click();
    await button(mobile, '退出').click();
    await button(mobile,'进入控制中心').waitFor();
    assert.equal(await mobile.getByText(literal,{exact:true}).count(),0);
    await page.reload();
    await button(page,'进入控制中心').waitFor();
    assert.deepEqual(issues, []);
    console.log('PASS sign-in, live inventory, edits, restrictions, escaping, filters, audit, mobile and logout.');
} finally {
    fixture.stdin.end();
    if (browser) await browser.close();
    const [code] = await closed;
    assert.equal(code,0);
}
