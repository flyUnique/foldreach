import { render } from 'preact';
import { useState } from 'preact/hooks';
import { BookOpen, Monitor, PanelsTopLeft, Settings2, ShieldAlert } from 'lucide-preact';
import { initLogging } from 'novnc-logging';
import { DeviceBook } from './core/book';
import { ensure, errors, reason } from './core/protocol';
import { getInfo, installBridge, isNative } from './platform/bridge';
import { deviceStore } from './platform/storage';
import { Notice, Props } from './ui/common';
import { Settings } from './ui/settings';
import { Devices } from './ui/devices';
import { Guide, Home } from './ui/home';
import { InvitationView, SessionView } from './ui/session';
import { Workbench } from './workspace/workbench';
import './ui/style.css';

initLogging('none');
const root = document.getElementById('app')!;
const tabs = [
    {title:'工作台',icon:PanelsTopLeft},
    {title:'已配对设备',icon:Monitor},
    {title:'使用指南',icon:BookOpen},
    {title:'设置',icon:Settings2}
];
const names = {browser:'浏览器',android:'Android',harmonyos:'HarmonyOS',windows:'Windows',linux:'Linux',macos:'macOS'};
function App({desk}:Props) {
    const [index,setIndex] = useState(0);
    if (desk.session) return <SessionView key={desk.session.id} desk={desk}/>;
    if(desk.info.auxiliary) return <div class="center"><section class="card stack session">
        <h1>远程查看已结束</h1>
        <Notice desk={desk}/>
        <button onClick={()=>desk.connect(desk.book.peers[0],'view')}>重新查看</button>
        <button onClick={()=>window.close()}>关闭窗口</button>
    </section></div>;
    if (desk.invitation) return <InvitationView desk={desk}/>;
    const platform = !isNative() && new URLSearchParams(location.search).get('client') === 'wechat'
        ? '微信小程序' : names[desk.info.platform];
    const choose = (i:number) => { setIndex(i); window.scrollTo(0,0); };
    return <div class="shell">
        <nav aria-label="主导航">
            <div class="brand"><img src="./icon.png" alt=""/><span><strong>折距</strong><em>Foldreach</em><small>折叠网络，直达桌面</small></span></div>
            <div class="tabs">
                {tabs.map(({title,icon:Icon},i) => <button key={i} aria-label={title} aria-current={index === i ? 'page' : undefined}
                    onClick={() => choose(i)}><Icon size={20}/>{title}
                    {i === 1 && desk.book.peers.length > 0 && <small>{desk.book.peers.length}</small>}</button>)}
            </div>
            <div class="platform"><Monitor size={16}/>{platform} · 0.5.2</div>
        </nav>
        <main>
            <header><h1>{tabs[index].title}</h1><span class="compact-brand"><img src="./icon.png" alt=""/><span>折距</span></span></header>
            <Notice desk={desk}/>
            {index === 0 ? <Home desk={desk} devices={() => choose(1)}/> :
                index === 1 ? <Devices desk={desk} home={() => choose(0)}/> :
                index === 2 ? <Guide desk={desk}/> : <Settings desk={desk}/>}
        </main>
    </div>;
}

async function start() {
    installBridge();
    const info = await getInfo();
    ensure((isNative() || window.isSecureContext) && typeof window.crypto?.getRandomValues === 'function' &&
        typeof RTCPeerConnection === 'function' && typeof BigInt === 'function' && typeof Object.hasOwn === 'function' &&
        typeof ResizeObserver === 'function' && typeof AbortController === 'function','unsupported');
    const book = await DeviceBook.load(deviceStore());
    const desk = new Workbench(book,info,() => render(<App desk={desk}/>,root));
    document.addEventListener('visibilitychange',() => { if (document.hidden) desk.background(); });
    window.addEventListener('pagehide',() => desk.destroy(),{once:true});
    window.addEventListener('pageshow',e => { if (e.persisted) location.reload(); });
    desk.start();
}

void start().catch(error => {
    render(<div class="center"><section class="card stack session"><ShieldAlert size={28}/><h1>暂时无法连接</h1>
        <p role="alert">{errors[reason(error,'unsupported')]}</p>
        <button onClick={() => location.reload()}>重新检查</button></section></div>,root);
});
