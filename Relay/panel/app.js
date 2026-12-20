'use strict';

const $ = id => document.getElementById(id);
const pages = {
    grants: ['设备对', '管理共享端主动纳管的跨网授权。每个方向单独设置访问上限。'],
    devices: ['设备', '设备上限会约束它作为共享端或访问端的全部受管设备对。'],
    network: ['运行状态', '观察协调服务与中继节点。连接数包含未纳管的连接，累计值从本次启动算起。'],
    events: ['操作记录', '最近 100 条受管登记、信令匹配和管理操作。时间按当前设备的时区显示。']
};
const caps = {control:'遵循本机授权', view:'仅查看', blocked:'禁止接入'};
const states = {waiting:'可接入', signaling:'信令中', reviewing:'近期复核', offline:'离线'};
const platforms = {windows:'Windows', macos:'Mac', linux:'Linux'};
const kinds = {
    started:'服务启动', restored:'从备份恢复并暂停', enrolled:'加入管理', online:'登记上线', paired:'匹配信令',
    restriction:'更改访问上限', renamed:'更新名称或分组'
};
const headings = {
    grants:['设备对 / 分组', '共享端 ← 访问端', '当前状态', '实际限制', '操作'],
    devices:['设备 / 分组', '角色', '关联设备对', '访问上限', '操作'],
    events:['时间', '事件', '对象', '访问上限']
};
const short = value => value.slice(0, 8).toUpperCase();
const clock = value => new Date(value * 1000).toLocaleTimeString('zh-CN',{hour12:false});
const date = value => new Date(value * 1000).toLocaleDateString('zh-CN');
const number = value => value.toLocaleString('zh-CN');
const size = 10;
let session, data, editing;
let page = 'grants', index = 0;
let devices, grants, roles;
let online = false;
let displayed = '';

function node(tag, style, text) {
    const result = document.createElement(tag);
    if (style) result.className = style;
    if (text !== undefined) result.textContent = text;
    return result;
}

function options(element, entries) {
    const before = element.value;
    element.replaceChildren(...entries.map(([value, label]) => new Option(label,value)));
    if (entries.some(([value]) => value === before)) element.value = before;
}

function titleFor(record) {
    return record.label || (platforms[record.platform] || '设备') + ' · ' + short(record.id);
}

function pairFor(record) {
    return record.label || '设备对 · ' + short(record.id);
}

function links(item) {
    return [titleFor(devices.get(item.hostID)), titleFor(devices.get(item.viewerID))];
}

function describe(event) {
    if (!event.target) return '协调服务';
    const item = (event.scope === 'grants' ? grants : devices).get(event.target);
    if (!item) return short(event.target);
    return event.scope === 'grants' ? pairFor(item) : titleFor(item);
}

function metric(label, value, tone) {
    const item = node('div', 'card metric');
    item.append(node('span','sub',label), node('b', tone, value));
    return item;
}

function paintMetrics() {
    const service = data.service;
    if (page === 'network') {
        $('metrics').replaceChildren(
            metric('当前连接', number(service.connections) + ' / ' + number(service.maxConnections)),
            metric('信令匹配', number(service.matches_total)),
            metric('触发限流', number(service.limited_total), service.limited_total ? 'bad' : ''),
            metric('策略复核通过', number(service.policy_checks_total), 'good'));
    } else {
        const waiting = data.grants.filter(row => row.state === 'waiting').length;
        const blocked = data.grants.filter(row => row.effective === 'blocked').length;
        $('metrics').replaceChildren(
            metric('可接入设备对', number(waiting), 'good'), metric('受管设备对', number(grants.size)),
            metric('已登记设备', number(devices.size)), metric('已禁止设备对', number(blocked), blocked ? 'bad' : ''));
    }
}

function paintNetwork() {
    const service = data.service;
    const nodes = node('section','card');
    nodes.append(node('h2', '', 'TURN 节点'),
        node('p','', 'TCP 3478 探测只反映服务是否响应。分配次数表示信令选用了该节点，实际媒体路径取决于 WebRTC。'));
    for (const item of service.nodes) {
        const row = node('div','stat');
        const badge = item.healthy === null ? node('span','tag','未探测') :
            item.healthy ? node('span','tag good','可达') : node('span','tag bad','探测失败');
        row.append(node('strong','', item.host), badge, node('span','sub', number(item.selections) + ' 次分配'));
        nodes.append(row);
    }
    const details = node('section','card');
    details.append(node('h2','','协调服务'), node('p','', service.relayOnly ? '仅使用 TURN 中继' : '优先直连，必要时使用 TURN 中继'));
    for (const [key, value] of [
        ['已运行', Math.floor(service.uptime/3600) + ' 小时 ' + Math.floor(service.uptime/60)%60 + ' 分钟'],
        ['等待中的登记', number(service.waiting) + ' / ' + number(service.maxWaiting)],
        ['每个来源每分钟请求上限', number(service.perMinute)],
        ['返回不可用', number(service.unavailable_total)], ['管理策略拒绝', number(service.managed_denied_total)],
        ['管理接口认证失败', number(service.admin_auth_failures_total)]
    ]) {
        const row = node('div','stat');
        row.append(node('span','sub',key), node('span','',value));
        details.append(row);
    }
    $('network').replaceChildren(nodes, details);
}

function paintFilters() {
    const events = page === 'events';
    $('group').hidden = events;
    if (!events) {
        const groups = [...new Set(data[page].map(row => row.group).filter(Boolean))];
        options($('group'), [['','全部分组'], ...groups.sort().map(team => [team,team])]);
    }
    const choices = events ? Object.entries(kinds) :
        [...(page === 'grants' ? Object.entries(states) : []), ...Object.entries(caps)];
    options($('filter'), [['',events ? '全部事件' : '全部状态'], ...choices]);
}

function matches(row, query) {
    const team = $('group').value;
    const filter = $('filter').value;
    if (page === 'events') {
        return (!filter || filter === row.kind) && [row.target, describe(row), kinds[row.kind]]
            .some(text => text && text.toLowerCase().includes(query));
    }
    if (team && team !== row.group) return false;
    if (filter && filter !== (row.effective || row.cap) && filter !== row.state) return false;
    const names = page === 'grants' ? [row.hostID, row.viewerID, ...links(row)] : [titleFor(row)];
    return [row.label, row.group, row.id, ...names].some(text => text.toLowerCase().includes(query));
}

function cell(value, sub, strong=false) {
    const item = node('div','cell');
    item.append(typeof value === 'string' ? node(strong ? 'strong' : 'span', '', value) : value);
    if (sub) item.append(node('small','',sub));
    return item;
}

function rowFor(item) {
    const row = node('div','row');
    if (page === 'events') {
        const from = item.previous && item.previous !== item.cap ? caps[item.previous] + ' → ' : '';
        row.append(cell(clock(item.at), date(item.at)), cell(kinds[item.kind]), cell(describe(item)),
            cell(item.cap ? from + caps[item.cap] : '—'));
    } else {
        const edit = node('button','','管理');
        edit.dataset.id = item.id;
        edit.disabled = !online;
        edit.addEventListener('click', () => openEditor(item));
        if (page === 'grants') {
            const [host, viewer] = links(item);
            const tone = {waiting:'good',reviewing:'active',signaling:'active'}[item.state] || '';
            const state = item.effective === 'blocked' ? node('span','tag bad','已禁止') :
                node('span','tag ' + tone,states[item.state]);
            row.append(cell(pairFor(item), item.group || '未分组', true), cell(host, '← ' + viewer),
                cell(state), cell(caps[item.effective],item.effective !== item.cap ? '受设备限制' : ''),edit);
        } else {
            const role = roles.get(item.id);
            const category = role.host && role.viewer ? '双向' : role.host ? '共享端' : '访问端';
            row.append(cell(titleFor(item),item.group || '未分组',true),cell(category,platforms[item.platform]),
                cell(number(role.host + role.viewer)), cell(caps[item.cap]),edit);
        }
    }
    [...row.children].forEach((element, i) => { element.dataset.title = headings[page][i]; });
    return row;
}

function paintList() {
    const query = $('search').value.trim().toLowerCase();
    const rows = data[page].filter(row => matches(row, query));
    const total = Math.ceil(rows.length / size);
    index = Math.min(index, Math.max(0,total - 1));
    $('count').textContent = number(rows.length) + ' 条记录' + (total > 1 ? ' · ' + (index + 1) + ' / ' + total : '');
    $('previous').disabled = index === 0;
    $('next').disabled = index + 1 >= total;
    $('previous').hidden = $('next').hidden = total < 2;
    const visible = rows.slice(index * size,(index + 1) * size);
    const identity = JSON.stringify([page, online, visible, page === 'grants' ? visible.map(links) :
        page === 'events' ? visible.map(describe) : visible.map(row => roles.get(row.id))]);
    if (identity === displayed) return;
    displayed = identity;
    const list = $('list');
    const focused = document.activeElement?.dataset.id;
    list.className = page;
    if (!visible.length) {
        const empty = node('div','empty');
        const noData = !data[page].length;
        empty.append(node('h2','', noData ? '还没有受管' + pages[page][0] : '未找到匹配的记录'),
            node('p','', noData ? '在共享电脑上为已配对设备开启跨网无人值守并选择由控制中心管理。登记成功后会自动显示。' :
                '请调整筛选条件或换个关键词。'));
        list.replaceChildren(empty);
        return;
    }
    const head = node('div','row head');
    head.setAttribute('aria-hidden','true');
    head.append(...headings[page].map(text => node('span','',text)));
    list.replaceChildren(head,...visible.map(rowFor));
    if (focused) [...list.querySelectorAll('button')].find(button => button.dataset.id === focused)?.focus();
}

function paint() {
    const network = page === 'network';
    $('inventory').hidden = network;
    $('network').hidden = !network;
    $('metrics').hidden = page === 'events';
    $('title').textContent = pages[page][0];
    $('subtitle').textContent = pages[page][1];
    $('note').textContent = page === 'grants' ?
        '“可接入”表示共享端在等待连接。“近期复核”表示最近 20 秒收到策略查询，无法据此判断是否正在共享桌面。' :
        page === 'events' ? '信令匹配后仍须进行双向身份验证。记录不包含桌面内容或输入。' : '';
    $('note').hidden = !$('note').textContent;
    paintMetrics();
    if (network) paintNetwork();
    else {
        paintFilters();
        paintList();
    }
}

function navigate(next) {
    page = next;
    index = 0;
    $('search').value = $('group').value = $('filter').value = '';
    for (const button of document.querySelectorAll('nav button')) {
        if (button.dataset.page === page) button.setAttribute('aria-current','page');
        else button.removeAttribute('aria-current');
    }
    paint();
    $('title').focus({preventScroll:true});
    window.scrollTo(0,0);
}

for (const button of document.querySelectorAll('nav button')) {
    button.addEventListener('click', () => navigate(button.dataset.page));
}
for (const id of ['search','group','filter']) {
    $(id).addEventListener('input', () => { index=0; paintList(); });
}
$('previous').addEventListener('click', () => { index--; paintList(); });
$('next').addEventListener('click', () => { index++; paintList(); });

function openEditor(item) {
    const pair = page === 'grants';
    editing = {item, page, busy:false};
    $('edit-title').textContent = pair ? pairFor(item) : titleFor(item);
    $('identity').open = false;
    const ids = pair ? [['共享端', item.hostID], ['访问端', item.viewerID]] : [['设备', item.id]];
    $('identifiers').replaceChildren(...ids.map(([role, id]) => {
        const block = node('div');
        block.append(node('small','', role + ' · ' + titleFor(devices.get(id))), node('code','',id));
        return block;
    }));
    $('name').value = item.label;
    $('team').value = item.group;
    $('cap').value = item.cap;
    $('scope').textContent = (pair ? '只影响这个方向。两台设备与设备对的限制中，最严格的一项生效。' :
        '影响这台设备参与的全部受管设备对。') + '管理操作无法授予超出共享端本机许可的权限。';
    $('edit-error').textContent = '';
    $('agree').checked = false;
    updateEditor();
    $('editor').showModal();
}

function updateEditor() {
    if (!editing) return;
    const cap = $('cap').value;
    const changed = cap !== editing.item.cap;
    $('confirm').hidden = !changed;
    $('warning').textContent = cap === 'blocked' ? '确认禁止受管接入。等待和信令将关闭，活动会话在下次复核时停止。' :
        cap === 'view' ? '确认将上限设为仅查看。已有控制会话在复核时会停止，符合条件的设备可以重新连接。' :
        '确认解除这项限制。原有本机授权仍然有效，其他限制仍会生效。';
    $('save').disabled = editing.busy || !online || changed && !$('agree').checked;
    for (const id of ['name','team','cap','agree','cancel']) $(id).disabled = editing.busy;
}

$('cap').addEventListener('change', () => { $('agree').checked = false; updateEditor(); });
$('agree').addEventListener('change',updateEditor);
$('cancel').addEventListener('click', () => $('editor').close());
$('editor').addEventListener('cancel', event => { if (editing?.busy) event.preventDefault(); });
$('editor').addEventListener('close', () => {
    $('edit').reset();
    $('identifiers').replaceChildren();
    editing = undefined;
});

async function request(current, path, options={}) {
    const timeout = AbortSignal.timeout(20000);
    return fetch(path, {
        ...options, credentials:'omit', cache:'no-store', redirect:'error',
        signal:AbortSignal.any([timeout,current.controller.signal]),
        headers:{Authorization:'Bearer ' + current.key, ...options.headers}
    });
}

$('edit').addEventListener('submit', async event => {
    event.preventDefault();
    if (!editing || $('save').disabled) return;
    const draft = editing;
    const current = session;
    draft.busy = true;
    updateEditor();
    const body = JSON.stringify({label:$('name').value, group:$('team').value, cap:$('cap').value,
        revision:draft.item.revision});
    try {
        const response = await request(current, '/api/' + draft.page + '/' + draft.item.id,
            {method:'PATCH',headers:{'Content-Type':'application/json'},body});
        if (draft !== editing || current !== session) return;
        if (response.status === 401) return signOut('管理密钥已失效，请重新输入。');
        if (response.ok) {
            $('editor').close();
            return;
        }
        $('edit-error').textContent = response.status === 409 ? '记录已被其他管理员修改。请取消后重新打开，核对最新限制。' :
            response.status === 400 ? '请检查名称和分组，移除特殊控制字符。' : '保存失败，请稍后重试。';
    } catch {
        if (draft === editing) $('edit-error').textContent = '暂时无法确认是否已保存，请关闭后核对最新记录。';
    } finally {
        if (draft === editing) { draft.busy = false; updateEditor(); }
    }
});

function signOut(reason='') {
    session?.controller.abort();
    if (session) session.key = '';
    session = data = editing = devices = grants = roles = undefined;
    displayed = '';
    online = false;
    if ($('editor').open) $('editor').close();
    for (const id of ['list','group','filter','network','metrics','identifiers','count','sync','alert']) {
        $(id).replaceChildren();
    }
    $('edit').reset();
    $('edit-title').textContent = '';
    $('signin').reset();
    $('search').value = '';
    $('login-error').textContent = reason;
    $('enter').disabled = false;
    $('shell').hidden = true;
    $('login').hidden = false;
    $('secret').focus();
}

function show(snapshot) {
    const first = !data;
    data = snapshot;
    online = true;
    devices = new Map(data.devices.map(item => [item.id,item]));
    grants = new Map(data.grants.map(item => [item.id,item]));
    roles = new Map(data.devices.map(item => [item.id,{host:0,viewer:0}]));
    for (const grant of data.grants) {
        roles.get(grant.hostID).host++;
        roles.get(grant.viewerID).viewer++;
    }
    $('sync').textContent = '已同步 ' + clock(data.now);
    $('sync').className = '';
    $('alert').textContent = data.service.storageOK ? '' : '存储不可用，受管接入已停止。请检查服务并重启。';
    if (!data.service.storageOK) online = false;
    if (first) {
        $('login').hidden = true;
        $('shell').hidden = false;
        navigate('grants');
    } else paint();
    updateEditor();
}

async function watch(current) {
    let retry = 1000;
    while (session === current) {
        try {
            const headers = data ? {'X-Wait-Version':data.version} : {};
            const response = await request(current, '/api/status', {headers});
            if (session !== current) return;
            if (response.status === 401) return signOut('管理密钥无效，请核对后重新输入。');
            if (response.status === 403) return signOut('请使用配置的管理地址打开页面。');
            if (!response.ok) throw new Error();
            const snapshot = await response.json();
            if (session !== current) return;
            show(snapshot);
            retry = 1000;
            await new Promise(done => setTimeout(done,300));
        } catch {
            if (session !== current) return;
            if (!data) return signOut('暂时无法连接控制中心，请检查服务后重试。');
            online = false;
            $('alert').textContent = '连接中断。当前显示上次同步的数据，正在尝试重新连接。';
            $('sync').textContent = '等待同步';
            $('sync').className = 'stale';
            paint();
            updateEditor();
            await new Promise(done => setTimeout(done,retry));
            retry = Math.min(15000,retry * 2);
        }
    }
}

$('signin').addEventListener('submit', event => {
    event.preventDefault();
    const key = $('secret').value.trim();
    $('secret').value = '';
    if (!/^[a-f0-9]{64}$/.test(key)) return signOut('请输入 64 位小写十六进制管理密钥。');
    $('login-error').textContent = '';
    $('enter').disabled = true;
    session = {key,controller:new AbortController()};
    watch(session);
});
$('logout').addEventListener('click', () => signOut());
window.addEventListener('pagehide', () => signOut());
