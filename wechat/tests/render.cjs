const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');

const source = fs.readFileSync(process.argv[2],'utf8');
const templates = vm.runInNewContext(source+';$gwx;', {window:{},global:{}}, {timeout:2000});
const styles = fs.readFileSync(process.argv[3],'utf8');
const root = path.resolve(__dirname,'../miniprogram');
const pages = require(path.join(root,'app.json')).pages;
const values = {input:'', saved:'', error:'', url:'', opening:false, hidden:false, canRetry:false};
function descendants(view) {
    if (!view || typeof view === 'string') return [];
    return [view,...(view.children || []).flatMap(descendants)];
}
global.Page = options => { global.current = options; };
for (const page of pages) {
    require(path.join(root,page+'.js'));
    const render = templates(page+'.wxml');
    const placeholder = render(values);
    const selected = render({...values, input:'https://desk.example.org', saved:'https://desk.example.org',
        url:'https://desk.example.org/?client=wechat', canRetry:true});
    const failed = render({...values, error:'重试', canRetry:true});
    assert.ok(!descendants(placeholder).some(node => node.tag === 'wx-web-view'));
    if (page.endsWith('controller/index')) {
        assert.equal(selected.children[0].tag, 'wx-web-view');
        assert.equal(selected.children[0].attr.src,'https://desk.example.org/?client=wechat');
        assert.ok(!descendants(failed).some(node => node.tag === 'wx-web-view'));
    } else {
        const submit = page => descendants(page).find(node => node.attr?.bindtap === 'open');
        assert.equal(submit(placeholder).attr.disabled,true);
        assert.equal(submit(selected).attr.disabled,false);
    }
    for (const tree of [placeholder,selected,failed]) {
        for (const node of descendants(tree)) {
            for (const [name,fn] of Object.entries(node.attr || {})) {
                if (name.startsWith('bind')) assert.equal(typeof global.current[fn], 'function',fn);
            }
        }
    }
}
assert.match(styles,/wxss|app\.wxss/);
assert.match(styles,/banner/);
console.log('PASS compiled Mini Program templates, bindings, conditional web-view and styles.');
