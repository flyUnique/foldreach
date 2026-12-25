import { useEffect, useRef, useState } from 'preact/hooks';
import { Cable, ChevronRight, CirclePause, Globe2, Monitor, MonitorCheck, MonitorSmartphone, Play, RefreshCw,
    ShieldCheck, Trash2, PanelsTopLeft, Power, PencilLine, Search, FileUp } from 'lucide-preact';
import { Peer, SavedHost, normalizeMac } from '../core/book';
import { endpointID, nativePort, nativeProtocolLabels, type NativeProtocol, validNativePort } from '../core/native-protocol';
import type { Permissions } from '../workspace/session';
import { maxFile, safeFilename } from '../core/transfer';
import type { Feature } from '../core/features';
import { Access, Reason, Route, defaultCoordinator, fingerprint, reason, shortID, validateRoute } from '../core/protocol';
import { Workbench } from '../workspace/workbench';
import { Dialog, ErrorLine, Heading, Mode, Props, act } from './common';

export const routeName = (route: Route) => (route.kind === 'lan' ? '局域网' : '跨网') + ' · ' + route.address;
export const accessName = (mode: Access) => mode === 'view' ? '仅查看' : '远程控制';

export function Options({value,set,mesh,lan,binding,control,offered=['audioPCM','display']}:{
    value:Permissions;set:(p:Permissions)=>void;mesh:boolean;lan?:boolean;binding?:string;control:boolean;offered?:readonly Feature[]}) {
    const sound=control && offered.includes('audioPCM');
    const display=control && offered.includes('display');
    if(!mesh && !lan && !sound && !display) return null;
    const active=[sound && value.audio && '系统声音',display && value.display && '多屏',mesh && value.managed && '集中管理',
        lan && value.advertise && '可发现',lan && value.binding && '跟随网卡'].filter(Boolean);
    return <details class="options">
        <summary>可选权限{active.length?' · '+active.join('、'):''}</summary>
        <div class="stack">
            {display && <label class="choice"><input type="checkbox" checked={!!value.display}
                onChange={event=>set({...value,display:event.currentTarget.checked})}/>允许切换至其他显示器</label>}
            {sound && <label class="choice"><input type="checkbox" checked={!!value.audio}
                onChange={event=>set({...value,audio:event.currentTarget.checked})}/>允许播放本机系统声音</label>}
            {lan && <><label class="choice"><input type="checkbox" checked={!!value.advertise}
                onChange={event=>set({...value,advertise:event.currentTarget.checked})}/>在局域网内发布本机在线状态</label>
                <small>只广播服务名和简短设备指纹。同一网络的其他设备可以看到广播。</small>
                {(binding || value.binding) && <><label class="choice"><input type="checkbox" checked={!!value.binding}
                    onChange={event=>set({...value,binding:event.currentTarget.checked?binding:undefined})}/>地址变化时跟随这张网卡</label>
                    <small>切换网络后仍可能在相同网卡接入。找不到原网卡或地址不唯一时停止等待。</small></>}
            </>}
            {mesh && <><label class="choice"><input type="checkbox" checked={!!value.managed}
                onChange={event=>set({...value,managed:event.currentTarget.checked})}/>交由协调服务集中管理</label>
                <small>服务会收到双方设备的公钥指纹和本机平台，可限制或禁止此授权。无法复核策略时将停止接入。</small></>}
        </div>
    </details>;
}

type Editor = 'host'|'grant'|'change';
export function AddressEditor({desk,action,peer,close}:Props & {action:Editor;peer?:Peer;close:()=>void}) {
    const old = action === 'grant' ? peer?.grant?.route : peer?.route;
    const host = action !== 'change';
    const [kind,setKind] = useState(old?.kind ?? (!host || desk.info.addresses.length ? 'lan' : 'mesh'));
    const [local,setLocal] = useState(old?.kind === 'lan' ? old.address : host ? desk.info.addresses[0] ?? '' : '');
    const [server,setServer] = useState(old?.kind === 'mesh' ? old.address : defaultCoordinator);
    const [token,setToken] = useState('');
    const [perms,setPerms]=useState<Permissions>(()=>({
        audio:peer?.grant?.audio,display:peer?.grant?.display,managed:peer?.grant?.managed,
        advertise:peer?.grant?.advertise,binding:peer?.grant?.binding
    }));
    const [knownOnly,setKnownOnly] = useState(false);
    const [byID,setByID] = useState(false);
    const [mode,setMode] = useState<Access>(desk.info.canControl && peer?.grant ? peer.grant.access : 'view');
    const [error,setError] = useState<Reason>();
    const keep = !!peer?.grant?.proof && peer.grant.route.address === server.trim().toLowerCase();
    const addr = (kind === 'lan' ? local : server).trim().toLowerCase();
    const title = action === 'host' ? '共享这台电脑' : action === 'grant' ? '管理无人值守授权' :
        peer?.route ? '更新接入地址' : '添加连接地址';
    const submit = () => {
        try {
            const route = validateRoute({kind,address:addr});
            if (action === 'host') desk.share(route,knownOnly,token,kind === 'mesh' && !knownOnly && byID);
            else if (action === 'grant') void desk.grant(peer!.key,mode,route,token,perms);
            else void desk.changeRoute(peer!.key,route);
            setToken('');
            close();
        } catch (e) { setError(reason(e,'invalid')); }
    };
    return <Dialog title={title} close={close}>
        {peer && <div class="row callout"><Monitor size={20}/><b class="mono">{shortID(peer.key)}</b>
            <small>{host ? '可访问本机的设备' : '远程设备'}</small></div>}
        <div class="segments" role="group" aria-label="网络方式">
            <button onClick={() => setKind('lan')} aria-pressed={kind === 'lan'}><Cable size={17}/>局域网</button>
            <button onClick={() => setKind('mesh')} aria-pressed={kind === 'mesh'}><Globe2 size={17}/>跨网</button>
        </div>
        {kind === 'lan' ? host ? desk.info.addresses.length ?
            <label>本机地址<select value={local} onChange={e => {setLocal(e.currentTarget.value);setPerms({...perms,binding:undefined});}}>
                {!desk.info.addresses.includes(local) && <option value={local} disabled>请选择当前的网卡</option>}
                {desk.info.addresses.map(address => <option key={address} value={address}>{address}</option>)}
            </select></label> : <p>未发现可用的局域网地址，请检查本机网络或使用跨网。</p>
            : <label>远程设备的局域网地址<input value={local} placeholder="192.168.1.20" inputMode="decimal"
                onInput={e => setLocal(e.currentTarget.value)}/></label>
            : <><label>协调服务域名<input value={server} placeholder="desk.example.org" autoCapitalize="none"
                autoComplete="off" spellcheck={false} onInput={e => setServer(e.currentTarget.value)}/></label>
                {host && <label>服务访问密钥<input value={token} autoComplete="off" type="password" maxLength={128}
                    placeholder={keep ? '留空沿用已有登记' : '输入服务端配置的密钥'} onInput={e => setToken(e.currentTarget.value)}/></label>}</>}
        {action === 'host' && <>
            {desk.book.peers.length > 0 && <label class="choice"><input type="checkbox" checked={knownOnly}
                onChange={e => setKnownOnly(e.currentTarget.checked)}/>仅接受已配对设备的请求</label>}
            {kind === 'mesh' && !knownOnly && <>
                <label class="choice"><input type="checkbox" checked={byID}
                    onChange={e => setByID(e.currentTarget.checked)}/>允许通过设备 ID 连接</label>
                {byID && <p>知道本机 ID 的人可发起请求。请与对方核对校验码后再批准。</p>}
            </>}
            <p>邀请 5 分钟内有效。{desk.info.canControl?'对方确认校验码后，你可以选择仅查看或允许控制。':'双方确认校验码后，本次仅共享画面。'}</p></>}
        {action === 'grant' && <>
            <Mode value={mode} choose={setMode} grant enabled={desk.info.canControl}/>
            <Options value={perms} set={setPerms} mesh={kind==='mesh'} lan={kind==='lan' && desk.info.discovery}
                binding={desk.info.adapters?.[local]} control={mode==='control'}/>
            <p class="caution">保存后，此设备{mode === 'control' ? '无需再次确认就能查看并操作当前桌面' : '无需再次确认就能查看当前桌面'}。请只授权你信任的设备。</p></>}
        {action === 'change' && <p>{peer?.route ? '只更新网络地址，仍会核验原设备身份。' :
            '填写对方电脑的接入地址。复用已有配对，对方仍需单独授权本机访问。'}</p>}
        <ErrorLine error={error}/>
        <button class="primary" onClick={submit} disabled={!addr || desk.changing ||
            (kind === 'mesh' && host && !keep && token.length < 32) ||
            (kind === 'lan' && host && !desk.info.addresses.includes(local))}>
            {action === 'host' ? '开启邀请' : action === 'grant' ? '保存授权' : '保存地址'}</button>
    </Dialog>;
}

function NativeProtocolDialog({desk,peer,close}:Props & {peer?:Peer;close:()=>void}) {
    const available = Object.keys(desk.info.protocols ?? {}) as NativeProtocol[];
    const [address,setAddress] = useState('');
    const [protocol,setProtocol] = useState<NativeProtocol>(available[0] ?? 'vnc');
    const [port,setPort] = useState(String(nativePort(available[0] ?? 'vnc')));
    const [error,setError] = useState(false);
    useEffect(() => { setPort(String(nativePort(protocol))); },[protocol]);
    const submit = () => {
        const value = Number(port);
        if ((peer && peer.route?.kind !== 'lan') || !/^[0-9]{1,5}$/.test(port) || !validNativePort(value)) { setError(true); return; }
        const host = peer?.route?.address ?? address.trim();
        setError(false);
        void desk.launchNative({protocol,host,port:value}).then(close).catch(() => setError(true));
    };
    return <Dialog title="系统远程协议" close={close}>
        {peer ? <div class="row callout"><Monitor size={20}/><b class="mono">{shortID(peer.key)}</b>
            <small>{peer.route?.address}</small></div> :
            <label>局域网主机地址<input value={address} inputMode="decimal" autoComplete="off" placeholder="192.168.1.20"
                onInput={event=>setAddress(event.currentTarget.value)}/></label>}
        {available.length ? <>
            <label>连接方式<select value={protocol} onChange={event=>setProtocol(event.currentTarget.value as NativeProtocol)}>
                {available.map(item=><option key={item} value={item}>{nativeProtocolLabels[item]}</option>)}
            </select></label>
            <label>服务端口<input inputMode="numeric" value={port} onInput={event=>setPort(event.currentTarget.value)}/></label>
            <p>仅支持私有 IPv4 地址。成功打开系统客户端后，本机会记录主机和端口。账户、密码和证书由系统客户端处理。</p>
            {error && <p class="warning" role="alert">无法启动系统客户端，请检查地址、端口和本机客户端安装。</p>}
            <button class="primary" disabled={desk.launching || (!peer && !address.trim())} onClick={submit}>
                {desk.launching ? '正在打开…' : '打开系统客户端'}</button>
        </> : <p>本机没有发现可用的系统远程客户端。</p>}
    </Dialog>;
}

function HostRow({desk,host}:Props & {host:SavedHost}) {
    let name:string, address:string, connect:()=>void|Promise<void>;
    const native = 'protocol' in host;
    if (native) {
        name = nativeProtocolLabels[host.protocol];
        address = host.host+':'+host.port;
        connect = ()=>desk.launchNative(host);
    } else {
        const peer = desk.book.find(host.key);
        if (!peer?.route) return null;
        name = peer.name || shortID(peer.key);
        address = routeName(peer.route);
        connect = ()=>desk.connect(peer,'view');
    }
    const unavailable = native && !desk.info.protocols?.[host.protocol];
    const disabled = desk.changing || desk.launching || !desk.info.unlocked;
    return <div class="device row wrap">
        <div class="grow">
            <strong>{name}</strong>
            <p>{address}</p>
            <small>{native ? '最近打开' : '最近连接'} · {new Date(host.at).toLocaleString('zh-CN')}</small>
            {unavailable && <p>请先安装对应的系统客户端。</p>}
        </div>
        <div class="row">
            <button disabled={disabled || unavailable} onClick={()=>act(desk,connect)}>{native ? '连接' : '仅查看'}</button>
            <button class="icon" disabled={disabled} aria-label={'移除主机 '+address}
                onClick={()=>act(desk,()=>desk.removeHost(host))}><Trash2 size={18}/></button>
        </div>
    </div>;
}

function ConnectedHosts({desk}:Props) {
    const [dialog,setDialog]=useState(false);
    const [expanded,setExpanded]=useState(false);
    const hosts = [...desk.book.connectedHosts,...desk.book.nativeHosts].sort((a,b)=>b.at-a.at);
    const canLaunch = Object.keys(desk.info.protocols ?? {}).length>0;
    if (!canLaunch && !hosts.length) return null;
    return <section class="card" aria-label="已连接主机">
        <div class="row wrap title"><MonitorCheck size={20}/><h2 class="grow">已连接主机</h2>
            {canLaunch && <button disabled={!desk.info.unlocked || desk.launching || desk.changing}
                onClick={()=>setDialog(true)}>连接局域网主机</button>}</div>
        <p>{hosts.length ? '移除主机仅删除本机快捷入口，保留配对和授权。' : '连接后会自动保存主机，方便下次访问。'}</p>
        {(expanded ? hosts : hosts.slice(0,3)).map(host=>
            <HostRow desk={desk} host={host} key={'key' in host ? host.key : endpointID(host)}/>)}
        {hosts.length>3 && <button class="quiet" onClick={()=>setExpanded(!expanded)}>
            {expanded ? '收起' : '查看全部 '+hosts.length+' 台主机'}</button>}
        {dialog && <NativeProtocolDialog desk={desk} close={()=>setDialog(false)}/>}
    </section>;
}

export function StandbyPanel({desk,manage}: Props & {manage?:()=>void}) {
    if (!desk.info.host || desk.info.portal || !desk.granted) return null;
    const ready = desk.standby?.active ?? 0;
    const paused = desk.book.paused;
    const on = !!ready && !paused;
    return <section class="card stack">
        <Heading icon={ShieldCheck} title={paused ? '无人值守已暂停' : on ? '无人值守在线' : '等待接入网络'} green={on}>
            {paused ? '恢复后，已授权的设备可直接连接。' :
                !desk.info.unlocked ? '请在本机登录并解锁桌面。' :
                '已授权 ' + desk.granted + ' 台设备，' + (on ? '正在等待连接。' : '请检查网络和授权地址。')}
        </Heading>
        <div class="row wrap"><button onClick={() => void desk.pause(!paused)} disabled={desk.changing}>
            {paused ? <Play size={16}/> : <CirclePause size={16}/>}{paused ? '恢复无人值守' : '暂停无人值守'}</button>
            {manage && <button class="quiet" onClick={manage}>管理授权<ChevronRight size={16}/></button>}</div>
    </section>;
}

function Profile({desk,peer,close}:Props & {peer:Peer;close:()=>void}) {
    const [name,setName]=useState(peer.name??'');
    const [group,setGroup]=useState(peer.group??'');
    const [mac,setMac]=useState(peer.mac??'');
    const [invalid,setInvalid]=useState(false);
    const groups=Array.from(new Set(desk.book.peers.map(p=>p.group).filter(Boolean)));
    const save=()=>{
        try {normalizeMac(mac.trim());} catch {setInvalid(true);return;}
        void desk.label(peer.key,name,group,mac);
        close();
    };
    return <Dialog title="设备资料" close={close}>
        <label>设备名称<input maxLength={40} value={name} placeholder={shortID(peer.key)}
            onInput={event=>setName(event.currentTarget.value)}/></label>
        <label>分组<input maxLength={24} value={group} placeholder="例如，工作室" list="known-groups"
            onInput={event=>setGroup(event.currentTarget.value)}/></label>
        <datalist id="known-groups">{groups.map(label=><option key={label} value={label}/>)}</datalist>
        {desk.info.wake && peer.route?.kind==='lan' && <>
            <label>唤醒用网卡地址（可选）<input autoComplete="off" spellcheck={false} placeholder="00:11:22:33:44:55"
                maxLength={17} value={mac} onInput={event=>{setMac(event.currentTarget.value);setInvalid(false);}}/></label>
            <small>需对方提前开启局域网唤醒。请求只在当前本地子网发送。</small></>}
        <details><summary>完整公钥指纹</summary><p class="mono fingerprint">{fingerprint(peer.key)}</p></details>
        {invalid && <ErrorLine error="profile"/>}
        <button class="primary" disabled={desk.changing} onClick={save}>保存资料</button>
    </Dialog>;
}

function Device({desk,peer,quick=false}: Props & {peer:Peer;quick?:boolean}) {
    const [dialog,setDialog] = useState<Editor|'remove'|'profile'|'protocol'>();
    const close = () => setDialog(undefined);
    const status = desk.online.get(peer.key);
    const hint=peer.route?.kind==='lan'?desk.nearby.get(peer.key):undefined;
    const id = shortID(peer.key);
    const [file,setFile]=useState<File>();
    const [invalid,setInvalid]=useState(false);
    const picker=useRef<HTMLInputElement>(null);
    useEffect(()=>{
        if(!file) return;
        const clear=()=>{setFile(undefined);};
        const timer=setTimeout(clear,300000);
        document.addEventListener('visibilitychange',clear);
        return ()=>{clearTimeout(timer);document.removeEventListener('visibilitychange',clear);};
    },[file]);
    const connect = (mode: Access) => act(desk,() => desk.connect(peer,mode,undefined,file));
    return <div class="device stack">
        <div class="row">
            <div class="grow">
                <div class="row wrap compact"><strong class={peer.name?'':'mono'}>{peer.name||id}</strong>
                    {peer.name && <small class="mono">{id}</small>}
                    {peer.group && <small class="tag">{peer.group}</small>}
                    {hint && <small class="tag on">局域网可见</small>}
                    {peer.route?.kind === 'mesh' && <small class={'tag'+(status ? ' on' : '')}>
                        {status ? '在线' : status === false ? '未在线' : desk.checking ? '查询中' : '状态未知'}</small>}
                    {!peer.route && <small class="tag">控制端</small>}</div>
                {peer.route && <p>{routeName(peer.route)}</p>}
            </div>
            {!quick && <button class="icon" aria-label={'编辑设备 '+id} onClick={()=>setDialog('profile')}><PencilLine size={18}/></button>}
            {!quick && <button class="icon" aria-label={'移除设备 '+id} onClick={() => setDialog('remove')}><Trash2 size={18}/></button>}
        </div>
        {hint && hint!==peer.route?.address && <div class="row wrap">
            <p class="grow">发现新的局域网地址 {hint}，连接时仍会核验原公钥。</p>
            <button onClick={()=>act(desk,()=>desk.changeRoute(peer.key,{kind:'lan',address:hint}))}>使用新地址</button>
        </div>}
        {peer.route && <div class="row wrap">
            <button disabled={desk.changing} onClick={() => connect('view')}>仅查看</button>
            <button disabled={desk.changing} class="primary" onClick={() => connect('control')}>控制</button>
            {!quick && peer.route.kind === 'lan' && Object.keys(desk.info.protocols ?? {}).length > 0 &&
                <button disabled={desk.changing} onClick={() => setDialog('protocol')}>系统协议</button>}
            {!quick && desk.info.windows && <button aria-label="独立窗口查看" onClick={()=>act(desk,()=>desk.openViewer(peer.key))}>
                <PanelsTopLeft size={17}/>独立查看</button>}
            {!quick && desk.info.wake && peer.mac && peer.route.kind==='lan' && <button onClick={()=>act(desk,()=>desk.wake(peer.key))}>
                <Power size={17}/>唤醒</button>}
            {!quick && <button class="quiet" onClick={() => setDialog('change')}>修改地址</button>}
        </div>}
        {peer.route && desk.mobileFiles && <>
            <input ref={picker} type="file" hidden aria-label="预选文件" onChange={event=>{
                const selected=event.currentTarget.files?.[0];
                event.currentTarget.value='';
                if(!selected) return;
                const ok=safeFilename(selected.name) && selected.size>0 && selected.size<=maxFile;
                setInvalid(!ok);
                setFile(ok?selected:undefined);
            }}/>
            {file?<div class="row wrap"><p class="grow filename">待发送 · {file.name}。连接后从会话工具发送。</p>
                <button onClick={()=>setFile(undefined)}>取消选择</button></div>:
                <button class="quiet" onClick={()=>picker.current?.click()}><FileUp size={17}/>连接前选择文件</button>}
            {invalid && <p class="warning" role="alert">请选择有效的非空文件，最大 32 MB。</p>}
        </>}
        {!quick && !peer.route && <div class="row wrap">
            <button class="quiet" disabled={desk.changing} onClick={() => setDialog('change')}>添加连接地址</button>
        </div>}
        {!quick && desk.info.host && <>
            {peer.grant && <p class="rule"><ShieldCheck size={16}/>{desk.info.portal?'此授权在 Wayland 下暂停':'已授权访问本机'} · {accessName(peer.grant.access)} · {routeName(peer.grant.route)}
                {peer.grant.managed?' · 集中管理':''}{peer.grant.display?' · 多屏':''}{peer.grant.audio?' · 系统声音':''}
                {peer.grant.binding?' · 跟随网卡':''}{peer.grant.advertise?' · 局域网可发现':''}</p>}
            <div class="row wrap">
                {!desk.info.portal && <button onClick={() => setDialog('grant')} disabled={!desk.info.unlocked || desk.changing}>
                    {peer.grant ? '管理授权' : '授权无人值守'}</button>}
                {peer.grant && <button class="danger quiet" disabled={desk.changing} onClick={() => void desk.revoke(peer.key)}>撤销授权</button>}
            </div></>}
        {dialog==='profile'?<Profile desk={desk} peer={peer} close={close}/>:dialog === 'remove' ? <Dialog title="移除这台设备？" close={close}>
            <p>这会删除本机保存的 {id} 和对应授权。对端保存的授权需要在对端撤销。</p>
            <div class="row"><button class="grow" onClick={close}>取消</button>
                <button class="danger solid grow" onClick={() => { close(); void desk.remove(peer.key); }}>移除设备</button></div></Dialog>
            : dialog === 'protocol' ? <NativeProtocolDialog desk={desk} peer={peer} close={close}/>
            : dialog && <AddressEditor desk={desk} action={dialog} peer={peer} close={close}/>}
    </div>;
}

function usePresence(desk: Workbench) {
    useEffect(() => {
        const check = () => { if (!document.hidden) void desk.checkOnline(); };
        check();
        const timer = setInterval(check,30000);
        return () => clearInterval(timer);
    },[desk]);
}

export function Quick({desk,all}:Props & {all:()=>void}) {
    const first = desk.book.peers.find(p => !!p.route);
    usePresence(desk);
    return first ? <section class="card">
        <div class="row title"><MonitorCheck size={20}/><h2 class="grow">快速连接</h2>
            <button class="quiet" onClick={all}>全部设备<ChevronRight size={16}/></button></div>
        <Device desk={desk} key={first.key} peer={first} quick/>
    </section> : null;
}

export function Devices({desk,home}:Props & {home:()=>void}) {
    usePresence(desk);
    const [find,setFind]=useState('');
    const [group,setGroup]=useState('');
    const groups=Array.from(new Set(desk.book.peers.map(p=>p.group).filter(Boolean))).sort();
    const match=find.trim().toLowerCase();
    const filtered=desk.book.peers.filter(peer=>(!group || peer.group===group) &&
        [peer.name,peer.group,peer.route?.address,shortID(peer.key)].some(value=>value?.toLowerCase().includes(match)));
    return <>
        <StandbyPanel desk={desk}/>
        <ConnectedHosts desk={desk}/>
        {(desk.book.peers.length>0 || !desk.book.nativeHosts.length) && <section class="card">
            {desk.book.peers.length ? <>
                <div class="row title"><Monitor size={20}/><h2 class="grow">已保存 {desk.book.peers.length} 台设备</h2>
                    {desk.book.peers.some(p => p.route?.kind === 'mesh' || p.route && desk.info.discovery) && <button class="quiet" disabled={desk.checking}
                        onClick={() => void desk.checkOnline()}><RefreshCw size={16}/>刷新</button>}</div>
                <div class="row wrap filters">
                    <div class="field row"><Search size={17}/><input type="search" aria-label="搜索设备" value={find}
                        placeholder="搜索名称、设备号或地址" onInput={event=>setFind(event.currentTarget.value)}/></div>
                    {(groups.length>0 || group) && <select aria-label="按分组筛选" value={group}
                        onChange={event=>setGroup(event.currentTarget.value)}>
                        <option value="">全部分组</option>{groups.map(g=><option key={g} value={g}>{g}</option>)}
                    </select>}
                </div>
                {filtered.map(peer => <Device desk={desk} key={peer.key} peer={peer}/>)}
                {!filtered.length && <div class="empty stack"><p>没有符合条件的设备</p>
                    <button onClick={()=>{setFind('');setGroup('');}}>清除筛选</button></div>}</>
                : <div class="empty stack"><span class="tile"><MonitorSmartphone size={26}/></span><h2>还没有已配对设备</h2>
                    <p>在工作台完成首次连接后，设备会保存在这里。</p>
                    <button onClick={home} class="primary">前往工作台</button></div>}
        </section>}
        <p class="foot">设备身份保存在本机。清除应用或站点数据后需要重新配对。</p></>;
}
