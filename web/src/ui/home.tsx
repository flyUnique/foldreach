import { useRef, useState } from 'preact/hooks';
import { ArrowRight, ArrowUpRight, ClipboardPaste, LockKeyhole, MonitorUp, ScanLine, ShieldCheck } from 'lucide-preact';
import { Access, Reason, defaultCoordinator, normalizeDeviceID, normalizeInvite, parseInvite, reason, shortID, validateRoute } from '../core/protocol';
import { ErrorLine, Heading, Mode, Props } from './common';
import { AddressEditor, Quick, StandbyPanel, routeName } from './devices';
import { Camera, Photo } from './scan';
import { invoke } from '../platform/bridge';

function NetworkArt() {
    return <svg class="art" viewBox="0 0 220 145" fill="none" aria-hidden="true">
        <defs><linearGradient id="glass" x1="0" x2="1" y1="0" y2=".8">
            <stop stop-color="#7360ff"/><stop offset=".55" stop-color="#3c92f3"/><stop offset="1" stop-color="#20cad9"/>
        </linearGradient></defs>
        <path stroke="#69F4D1" stroke-width="2.6" stroke-dasharray="3 6" stroke-linecap="round"
            d="M16 93c36 33 60 13 84-5S141 23 193 54"/>
        <g fill="#6ef3d0"><circle cx="16" cy="93" r="4"/><circle cx="193" cy="54" r="4"/><circle cx="149" cy="44" r="3.5"/></g>
        <g transform="rotate(-7,83,73)" stroke="#fff" stroke-width="3" stroke-linecap="round" stroke-linejoin="round">
            <rect x="29" y="30" width="101" height="65" rx="9" fill="url(#glass)"/>
            <path d="M80 95v9m-16 0h32M67 74l9-9m-8 0h8v8m14-22-8 8m0-8v8h8"/>
        </g>
        <g transform="rotate(10,160,91)" stroke="#fff" stroke-width="3" stroke-linecap="round" stroke-linejoin="round">
            <rect x="137" y="58" width="45" height="76" rx="9" fill="url(#glass)"/>
            <path d="m150 104 7-7m-6 0h6v6m11-16-6 6m0-6v6h6m-14 34h10" stroke-width="2.4"/>
        </g>
    </svg>;
}

function Connect({desk}:Props) {
    const [value,setValue] = useState('');
    const [mode,setMode] = useState<Access>('view');
    const [error,setError] = useState<Reason>();
    const [camera,scan] = useState(false);
    const [manual,showManual] = useState(false);
    const field = useRef<HTMLInputElement>(null);
    const id = normalizeDeviceID(value);
    const saved = id && desk.book.peers.find(peer => shortID(peer.key) === id)?.route;
    const [override,setOverride] = useState<string>();
    const server = override ?? (saved && saved.kind === 'mesh' ? saved.address : defaultCoordinator);
    const change = (code: string) => {
        setValue(code.includes(':') ? normalizeInvite(code) : code);
        setOverride(undefined);
        setError(undefined);
        showManual(false);
    };
    const fail = () => { scan(false); setError('scan'); };
    let target: string|undefined;
    try {
        const invite = parseInvite(value);
        target = shortID(invite.key) + ' · ' + routeName(invite.route);
    } catch { /* show specific validation only after an explicit submit */ }
    const onCode = (code: string) => {
        scan(false);
        try { parseInvite(code); change(code); }
        catch (e) { setError(reason(e,'scan')); }
    };
    const scanNative = async () => {
        scan(true);
        try {
            const code = await invoke<string>('scan',{},90000);
            if (field.current && code) onCode(code);
        } catch { if (field.current) fail(); }
        finally { scan(false); }
    };
    const paste = async () => {
        try {
            const code = await navigator.clipboard.readText();
            if (field.current) change(code);
        } catch { showManual(true); field.current?.focus(); }
    };
    return <form class="card stack" onSubmit={e => {
        e.preventDefault();
        try {
            if (id) {
                if (server.trim() || !saved || saved.kind !== 'mesh') {
                    try { validateRoute({kind:'mesh',address:server.trim()}); }
                    catch { setError('deviceID'); return; }
                }
                desk.connectID(id,server,mode);
            } else desk.pair(value,mode);
            change('');
        } catch (e) { setError(reason(e,'invalid')); }
    }}>
        <Heading title="连接远程桌面" icon={ArrowUpRight}>输入 10 位设备 ID 或粘贴配对码。首次跨网连接前，请让共享端开启 ID 邀请。</Heading>
        <div class="field row">
            <input data-invitation ref={field} aria-label="设备 ID 或配对码" placeholder="输入设备 ID 或粘贴配对码" autoComplete="off" autoCapitalize="none"
                spellcheck={false} maxLength={1536} value={value} onInput={e => change(e.currentTarget.value)}/>
            {typeof navigator.clipboard?.readText === 'function' && <button type="button" data-paste-invitation onClick={event=>{if(!event.defaultPrevented) void paste();}}><ClipboardPaste size={16}/>粘贴</button>}
        </div>
        {id && <>
            <label>协调服务域名<input value={server} placeholder="与共享端使用相同的域名" autoCapitalize="none"
                autoComplete="off" spellcheck={false} onInput={e => {setOverride(e.currentTarget.value); setError(undefined);}}/></label>
            <p class="pair-target">设备 ID · {id}{saved && saved.kind === 'mesh' && ' · 已配对'}</p>
        </>}
        {manual && <p>请在输入框内长按或使用键盘粘贴配对码。</p>}
        {target && <p class="pair-target"><ShieldCheck size={17}/>{target}</p>}
        <ErrorLine error={error}/>
        {desk.info.platform === 'harmonyos' ? desk.info.camera &&
            <button type="button" class="quiet" disabled={camera} onClick={scanNative}><ScanLine size={17}/>扫码或选图</button>
            : <div class="row wrap scan-actions">
            {desk.info.camera && <button class="quiet" type="button" onClick={() => scan(true)}><ScanLine size={17}/>扫码</button>}
            <Photo onCode={onCode} failed={fail}/>
        </div>}
        <div class="connect-row">
            <Mode value={mode} choose={setMode}/>
            <button type="submit" disabled={!value || desk.changing} class="primary">连接<ArrowRight size={16}/></button>
        </div>
        {camera && desk.info.platform !== 'harmonyos' && <Camera onCode={onCode} failed={fail} close={() => scan(false)}/>}
    </form>;
}

export function Home({desk,devices}:Props & {devices:()=>void}) {
    const [host,setHost] = useState(false);
    return <>
        <section class="identity">
            <div class="identity-details"><div class="eyebrow"><i/>本机设备 ID <span class="brand-chip">FOLDREACH / PRIVATE MESH</span></div>
                <div class="id-number mono">{shortID(desk.book.identity.key)}</div>
                <strong class="identity-tagline">折叠网络，直达桌面</strong>
                <span>{desk.info.portal?'Wayland 共享需逐次确认':'开启跨网 ID 邀请后，双方仍需核对校验码'}</span></div>
            <NetworkArt/>
        </section>
        <Quick desk={desk} all={devices}/>
        <Connect desk={desk}/>
        {desk.info.host && <>
            <StandbyPanel desk={desk} manage={devices}/>
            <section class="card host-entry">
                <Heading icon={MonitorUp} title="共享这台电脑" green>
                    {desk.info.portal ? desk.info.unlocked ? 'Wayland 仅支持手动共享。批准后请在系统中选择屏幕。' :
                        '请解锁 Wayland 桌面，确认屏幕共享门户和 PipeWire 可用。' :
                        !desk.info.unlocked ? desk.info.platform === 'linux' ?
                        '请使用已解锁的 X11 桌面，并检查系统登录会话。' : '请登录并解锁本机桌面。' :
                        desk.info.canControl ? '开启邀请，核对后决定对方能否控制。' : '当前系统只允许共享画面。'}
                </Heading>
                <button onClick={() => setHost(true)} disabled={desk.changing || !desk.info.unlocked}>开启邀请</button>
            </section>
            {host && <AddressEditor desk={desk} action="host" close={() => setHost(false)}/>}
        </>}
        <div class="foot"><LockKeyhole size={14}/>桌面画面与操作端到端加密</div>
    </>;
}

export function Guide({desk}:Props) {
    return <>
        <section class="card stack guide">
            <Heading icon={ShieldCheck} title="首次连接" green>只连接自己拥有或已获准使用的设备。</Heading>
            <ol><li>在 Mac、Windows 或 Linux 的工作台开启共享邀请。</li>
                <li>跨网时可勾选「允许通过设备 ID 连接」。控制端输入设备 ID 和相同的协调服务域名，也可扫码或粘贴配对码，选择「仅查看」或「请求控制」。</li>
                <li>仔细核对双方显示的 8 位校验码。完全相同再确认，最后由共享端批准。</li></ol>
        </section>
        <section class="card stack guide"><h2>无人值守</h2>
            <p>共享端明确授予权限后，打开「已配对设备」即可再次连接。若只记住设备，共享端仍需开启邀请。</p>
            <p>锁屏 Mac 需要另行授权锁屏控制，并打开系统的屏幕共享。选择「控制」，根据系统提示登录。仅在可信设备上输入账户信息。</p>
            {desk.info.host && <>
                <p>两台电脑只需配对一次。交换角色时，请在对方的「已配对设备」里授权本机，再在本机为对方「添加连接地址」。</p>
                <p>本机锁屏、休眠或退出登录会结束共享。保持当前用户登录且桌面解锁。可在系统托盘暂停接入或完全退出。</p>
            </>}
        </section>
        <section class="card stack guide"><h2>网络与操作</h2>
            <p>局域网适合同一网络或已有专网。跨网连接需要配置协调服务，优先直连，必要时经 TURN 中继。</p>
            {desk.info.platform === 'browser' && <p>网页仅连接本站网关允许的地址。请确认站点可信。更换浏览器、域名或清除站点数据会改变设备身份。</p>}
            <p>控制时点按或拖动画面，使用工具栏发送文字、按键或滚动。实体键盘在画面聚焦时生效，按 Shift + Esc 退出键盘控制。</p>
            <p>触屏上轻点左击、长按右击，双指滑动滚动。双指张开可放大画面，放大后双指移动视野，点「还原画面」恢复原大小。电脑上可用画面右上角的加减按钮缩放，按住鼠标中键拖动画面。</p>
        </section>
        <p class="foot">Foldreach 0.5.2 · 本机 {shortID(desk.book.identity.key)}</p>
    </>;
}
