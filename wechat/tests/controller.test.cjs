const test = require('node:test');
const assert = require('node:assert/strict');
const { normalize, accepts } = require('../miniprogram/origin');

test('only HTTPS business domains, never pairing data, tokens or query parameters',() => {
    assert.equal(normalize('  https://Desk.example.org/ '),'https://desk.example.org');
    assert.equal(normalize('desk.example.org'),'https://desk.example.org');
    for (const invalid of ['',null,{},'desk','https://localhost','http://desk.example.org','cloud.wechat://desk.test',
        'https://10.0.0.1','https://[::1]','example.net:8443','https://desk.example.org/?invite=1',
        'https://desk.example.org/index.html','example.org#key','https://desk.example.org@trap.net',
        'https://desk.example.org\\@trap.net','ftp://desk.example.org','desk..example.org','desk.example.org.',
        'foldreach:1:anything','www.中文.org','127.0.0.0x7f','-desk.example.org','desk.' + 'a'.repeat(64)]) {
        assert.equal(normalize(invalid),'');
    }
    const sites=['https://desk.example.org'];
    assert.equal(accepts('https://desk.example.org',sites),true);
    assert.equal(accepts('https://desk.example.org.trap.net',sites),false);
    assert.equal(accepts('javascript:alert(1)',[]),false);
});

function platform() {
    const storage = new Map();
    const pages = [];
    const app = {};
    const actions = [];
    global.getApp = () => app;
    global.Page = methods => {
        methods.data = {...methods.data};
        methods.setData = input => Object.assign(methods.data,input);
        pages.push(methods);
    };
    global.wx = {
        hideShareMenu() {},
        getStorageSync: key => storage.get(key),
        setStorageSync: (key,value) => storage.set(key,value),
        removeStorageSync: key => storage.delete(key),
        navigateTo: args => actions.push({navigate:args}),
        showModal: args => actions.push({modal:args}),
        scanCode: args => actions.push({scan:args})
    };
    for (const name of ['home','controller']) {
        const pagePath = require.resolve('../miniprogram/pages/'+name+'/index');
        delete require.cache[pagePath];
        require(pagePath);
    }
    const [home,controller] = pages;
    home.onLoad({origin:'https://trap.net'});
    return {actions,storage,home,controller,app};
}

test('home confirms a trusted origin once and never appends credentials to navigation',() => {
    const {home,controller,storage,actions} = platform();
    assert.equal(home.data.input,'');
    home.edit({detail:{value:'Desk.example.org'}});
    home.open();
    assert.equal(actions.length,1);
    const {modal} = actions.shift();
    assert.ok(modal.content.includes('https://desk.example.org'));
    assert.equal(storage.size,0);
    modal.success({cancel:true});
    assert.equal(actions.length,0);
    home.open();
    actions.shift().modal.success({confirm:true});
    assert.deepEqual([...storage.values()],['https://desk.example.org']);
    assert.equal(actions.shift().navigate.url,'/pages/controller/index');
    controller.onLoad({origin:'https://trap.net'});
    assert.equal(controller.data.url,'https://desk.example.org/?client=wechat');
    controller.onHide();
    assert.equal(controller.data.url,'');
    controller.onShow();
    assert.equal(controller.data.url,'');
    controller.reopen();
    assert.equal(controller.data.url,'https://desk.example.org/?client=wechat');
    controller.failed();
    assert.equal(controller.data.url,'');
    assert.ok(controller.data.error);
    home.onShow();
    home.open();
    assert.ok(actions.shift().navigate);
    home.forget();
    assert.equal(storage.size,0);
    assert.equal(home.data.input,'');
});

test('scan cannot change trust or leak non-site QR data, direct routes cannot launch a controller', () => {
    const {home,controller,storage,actions} = platform();
    controller.onLoad({origin:'https://desk.example.org'});
    assert.ok(!controller.data.url);
    controller.reopen();
    assert.ok(!controller.data.url);
    home.scan();
    actions.shift().scan.success({result:'foldreach:1:sensitive'});
    assert.equal(home.data.input,'');
    assert.ok(!JSON.stringify(home.data).includes('sensitive'));
    home.scan();
    actions.shift().scan.success({result:'https://desk.example.org/'});
    assert.equal(home.data.input,'https://desk.example.org');
    assert.equal(actions.length,0);
    assert.equal(storage.size,0);
    home.open();
    actions.shift().modal.success({confirm:true});
    actions.shift();
    home.onShow();
    home.edit({detail:{value:'second.example.org'}});
    home.open();
    assert.ok(actions.shift().modal);
});
