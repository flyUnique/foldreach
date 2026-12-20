import { useEffect, useRef, useState } from 'preact/hooks';
import { ArrowDown, ArrowUp, ChevronsLeftRight, CornerDownLeft, Delete, Keyboard, LockKeyhole, Minimize,
    Maximize2, Minimize2, Minus, Plus, Monitor, PhoneOff, SendHorizontal, ShieldCheck } from 'lucide-preact';
import { keyEvent, splitText } from '../core/controls';
import { validCredential } from '../core/login';
import { shortID } from '../core/protocol';
import { bindControls } from '../platform/controls';
import { bindTouch } from '../platform/touch';
import { LoginClient } from '../platform/login';
import { Session } from '../workspace/session';
import { Countdown, Heading } from './common';
import { Incoming, SessionTools, ToolsButton } from './tools';
import { accessName } from './devices';

type Active = {session:Session};
function Video({session}:Active) {
    const video = useRef<HTMLVideoElement>(null);
    const [ready,setReady] = useState(false);
    const [tap,setTap] = useState(false);
    const [zoom,setZoom] = useState(1);
    const touch = useRef<ReturnType<typeof bindTouch>>();
    const control = session.mode === 'control';
    const stream = session.screen;
    useEffect(() => {
        const element = video.current!;
        if (!stream) return;
        setZoom(1);
        element.srcObject = stream;
        void element.play().catch(() => { if(element.srcObject===stream) setTap(true); });
        const detach = control ? bindControls(element,input => session.send(input)) : undefined;
        const gestures = bindTouch(element,control ? input => session.send(input) : undefined,setZoom);
        touch.current = gestures;
        return () => {
            gestures.close();
            touch.current=undefined;
            detach?.();
            element.pause();
            element.srcObject=null;
        };
    },[session,stream,control]);
    return <div class="view">
        <video ref={video} autoPlay muted playsInline disablePictureInPicture tabIndex={control ? 0 : -1}
            aria-label="远程画面"
            onPlaying={() => { setReady(true); setTap(false); }}/>
        {ready && <div class="zoom row" role="group" aria-label="本机画面缩放">
            <button class="icon" aria-label="缩小画面" disabled={zoom<=1} onClick={()=>touch.current?.scale(0.8)}><Minus size={16}/></button>
            <button title="按视频像素显示，最大放大至 5 倍" aria-label="原始像素" onClick={()=>touch.current?.scale(0)}>1∶1</button>
            <button class="icon" aria-label="放大画面" disabled={zoom>=5} onClick={()=>touch.current?.scale(1.25)}><Plus size={16}/></button>
            {zoom>1 && <button class="restore" title="按住鼠标中键拖动画面" onClick={() => touch.current?.reset()}>
                <Minimize size={16}/>还原画面</button>}
        </div>}
        {!ready && <div class="video-wait">
            {tap ? <button onClick={() => void video.current?.play()}>点按显示画面</button> : <><div class="spinner"/>正在接收画面</>}
        </div>}
    </div>;
}

function LoginDisplay({client}:{client:LoginClient}) {
    const area = useRef<HTMLDivElement>(null);
    useEffect(() => {
        const node = area.current!;
        node.appendChild(client.target);
        window.dispatchEvent(new Event('resize'));
        return () => client.target.remove();
    },[client]);
    return <div class="view" ref={area} aria-label="Mac 系统登录画面"/>;
}

function Keys({session}:Active) {
    const login = session.login;
    const text = useRef<HTMLInputElement>(null);
    const click = (code: string, symbol: number) => {
        if (login) login.key(symbol,code);
        else for (const down of [true,false]) {
            const input = keyEvent({code},down);
            if (input) session.send(input);
        }
    };
    const submit = () => {
        if (login || !text.current) return;
        const value = text.current.value;
        text.current.value = '';
        for (const part of splitText(value)) session.send({text:{_0:part}});
        text.current.focus();
    };
    const loginInput = (input: HTMLInputElement) => {
        if (!login || document.hidden) return;
        const value = input.value;
        input.value = '';
        for (const c of value) {
            const cp = c.codePointAt(0)!;
            if (cp >= 32) login.key(cp <= 0xff ? cp : 0x1000000 + cp);
        }
    };
    return <div class="keys stack">
        <div class="row">
            {login ? <input autoFocus type="password" autoComplete="off" autoCapitalize="none" autoCorrect="off"
                spellcheck={false} aria-label="发送按键到 Mac 登录画面" placeholder="按键直接发送至登录画面"
                onInput={event => { if (!(event as InputEvent).isComposing) loginInput(event.currentTarget); }}
                onCompositionEnd={e => loginInput(e.currentTarget)}
                onKeyDown={e => {
                    if (e.key === 'Backspace') click('Backspace',0xff08);
                    if (e.key === 'Enter') click('Enter',0xff0d);
                }}/>
                : <><input autoFocus autoComplete="off" maxLength={512} placeholder="发送文字到远程桌面" ref={text}
                    onKeyDown={e => { if (e.key === 'Enter' && !e.isComposing) submit(); }}/>
                    <button aria-label="发送文字" class="primary icon" onClick={submit}><SendHorizontal size={18}/></button></>}
        </div>
        <div class="row wrap tight">
            <button onClick={() => click('Escape',0xff1b)}>Esc</button>
            <button onClick={() => click('Tab',0xff09)}>Tab</button>
            <button aria-label="退格" onClick={() => click('Backspace',0xff08)}><Delete size={17}/></button>
            <button aria-label="回车" onClick={() => click('Enter',0xff0d)}><CornerDownLeft size={17}/></button>
            {!login && <>
                <button aria-label="向上滚动" onClick={() => session.send({scroll:{_0:160}})}><ArrowUp size={17}/></button>
                <button aria-label="向下滚动" onClick={() => session.send({scroll:{_0:-160}})}><ArrowDown size={17}/></button></>}
        </div>
    </div>;
}

export function Viewer({session}:Active) {
    const [keys,setKeys] = useState(false);
    const [tools,setTools]=useState(false);
    const open=()=>{setKeys(false);setTools(true);};
    const [full,setFull] = useState(false);
    const container = useRef<HTMLDivElement>(null);
    const login = session.login;
    useEffect(() => {
        const update = () => setFull(!!document.fullscreenElement);
        document.addEventListener('fullscreenchange',update);
        return () => { document.removeEventListener('fullscreenchange',update); };
    },[]);
    async function toggleFull() {
        try {
            if (document.fullscreenElement) await document.exitFullscreen();
            else await container.current?.requestFullscreen();
        } catch { setFull(false); }
    }
    return <div class="stage" ref={container}>
        <div class="tools row wrap">
            {login ? <ShieldCheck size={19}/> : <Monitor size={19}/>}
            <div class="grow">
                <b class="mono">{shortID(session.key)}</b>
                <div class="meta">{login ? 'Mac 系统登录' : accessName(session.mode)} · <Path session={session}/></div>
            </div>
            {!login && session.tools && <ToolsButton session={session} open={open}/>}
            {session.mode === 'control' && <button class="icon" aria-label="键盘" aria-pressed={keys}
                onClick={() => setKeys(!keys)}><Keyboard size={19}/></button>}
            {document.fullscreenEnabled && <button class="icon fullscreen" aria-label={full ? '退出全屏' : '全屏'} onClick={toggleFull}>
                {full ? <Minimize2 size={18}/> : <Maximize2 size={18}/>}</button>}
            <button class="solid danger" onClick={() => session.stop()}><PhoneOff size={16}/>断开</button>
        </div>
        {!login && <Incoming session={session} open={open}/>}
        {!login && session.tools?.switching && <div role="status" class="screen-changing">正在切换显示器，输入已暂停。</div>}
        {tools && !login && session.tools && <SessionTools session={session} close={()=>setTools(false)}/>}
        {login ? <LoginDisplay client={login}/> : <Video session={session}/>}
        {keys && session.mode === 'control' && <Keys session={session}/>}
    </div>;
}

export function Path({session}:Active) {
    if (session.relayed == null) return <span>已加密</span>;
    return <span class="path"><ChevronsLeftRight size={14}/>{session.relayed ? '中继' : '直连'}</span>;
}

export function SystemLogin({session}:Active) {
    const client = session.login;
    const username = useRef<HTMLInputElement>(null);
    const password = useRef<HTMLInputElement>(null);
    const [failed,setFailed] = useState(false);
    useEffect(() => () => { if (password.current) password.current.value = ''; },[]);
    const signIn = () => {
        const user = username.current?.value ?? '';
        const pass = password.current?.value ?? '';
        if (!validCredential(user) || !validCredential(pass)) { setFailed(true); return; }
        if (password.current) password.current.value = '';
        if (username.current) username.current.value = '';
        try { client?.submit(user,pass); } catch { session.stop('signIn'); }
    };
    if (client?.state === 'display') return <Viewer session={session}/>;
    return <div class="center"><section class="card stack session">
        <div class="row"><span class="tag on">设备 {shortID(session.key)}</span><span class="grow"/><Countdown until={session.deadline}/></div>
        <Heading icon={LockKeyhole} title="Mac 系统登录">请确认这是你信任的 Mac。账户由该 Mac 的屏幕共享服务验证。</Heading>
        {client?.state === 'credentials' ? <>
            <label>Mac 账户<input ref={username} placeholder="账户名称" autoComplete="off" autoCapitalize="none" spellcheck={false}/></label>
            <label>登录密码<input ref={password} type="password" autoComplete="off" placeholder="输入 Mac 登录密码"
                onKeyDown={e => { if (e.key === 'Enter') signIn(); }}/></label>
            {failed && <p class="warning" role="alert">两项都需填写，每项最多 63 个 UTF-8 字节。</p>}
            <button class="primary" onClick={signIn}>登录</button>
            <p>Foldreach 不保存密码。请勿在共享设备上使用浏览器记住密码。</p>
        </> : <div class="callout row"><div class="spinner"/>{client?.state === 'authenticating' ? '正在验证账户' : '正在等待 Mac 屏幕共享'}</div>}
        <button class="danger" onClick={() => session.stop()}>取消登录</button>
    </section></div>;
}
