import { useEffect, useRef, useState } from 'preact/hooks';
import { Archive, ArrowDownLeft, ArrowUpRight, Download, FolderOpen, History, Laptop,
    RefreshCw, ShieldCheck, Trash2 } from 'lucide-preact';
import { ensure, errors, fingerprint, shortID } from '../core/protocol';
import { maxBackupBytes, openRecovery, sealRecovery } from '../core/recovery';
import { saveAs, readFile } from '../platform/files';
import { invoke } from '../platform/bridge';
import { Dialog, Heading, Props } from './common';
import { accessName } from './devices';

type Backup='save'|'restore';
function RecoveryDialog({desk,mode,close}:Props & {mode:Backup;close:()=>void}) {
    const save=mode==='save';
    const [busy,setBusy]=useState(false);
    const [error,setError]=useState('');
    const input=useRef<HTMLInputElement>(null);
    const password=useRef<HTMLInputElement>(null);
    const repeat=useRef<HTMLInputElement>(null);
    const [file,setFile]=useState<File>();
    const controller=useRef(new AbortController());
    useEffect(()=>()=>controller.current.abort(),[]);
    const run=async()=>{
        const pass=password.current?.value??'';
        if(pass.trim().length<12 || (save && pass!==repeat.current?.value)) {
            setError(save?'请使用至少 12 个字符的口令，并确保两次输入一致。':'请输入至少 12 个字符的备份口令。');
            return;
        }
        setError('');
        setBusy(true);
        const signal=controller.current.signal;
        try {
            if(save) {
                const bytes=await sealRecovery(desk.book.recovery(),pass);
                try {
                    if(!await saveAs('Foldreach.frbk',bytes,signal)) return;
                    if(!signal.aborted) {
                        desk.clearNotice();
                        desk.notice='已请求保存加密备份，请妥善保管文件和口令。';
                    }
                } finally { bytes.fill(0); }
            } else {
                ensure(file && desk.book.pristine && !desk.busy,'backup');
                const bytes=await readFile(file,maxBackupBytes);
                const recovery=await openRecovery(bytes,pass);
                if(signal.aborted) return;
                ensure(desk.book.pristine && !desk.busy,'backup');
                await desk.restore(recovery);
            }
            if(!signal.aborted) close();
        } catch { if(!signal.aborted) setError(save?'无法保存备份，请检查存储空间和文件权限。':errors.backup); }
        finally { if(!signal.aborted) setBusy(false); }
    };
    return <Dialog title={save?'创建加密备份':'从备份恢复'} close={close}>
        <p>{save?'备份中含有本机身份私钥、设备名称和接入地址。取得文件和口令的人可使用你的身份。请分开保管。':
            '恢复将替换这台新设备的身份。请确保旧设备已停用，以免两台设备使用同一身份。恢复后本机接入保持暂停。'}</p>
        {!save && <><input type="file" ref={input} hidden aria-label="恢复文件"
            onChange={e=>setFile(e.currentTarget.files?.[0])}/>
            <button disabled={busy} onClick={()=>input.current?.click()}><FolderOpen size={17}/>
                <span class="filename">{file?.name||'选择备份文件'}</span></button></>}
        <label>备份口令<input ref={password} type="password" autoComplete="off" maxLength={256} disabled={busy}
            placeholder="至少 12 个字符"/></label>
        {save && <label>再次输入口令<input ref={repeat} type="password" autoComplete="off" maxLength={256} disabled={busy}/></label>}
        {error && <p class="warning" role="alert">{error}</p>}
        <button class="primary" disabled={busy || (!save && !file)} onClick={()=>void run()}>
            {busy?'处理中…':save?'导出加密备份':'确认恢复'}</button>
    </Dialog>;
}

type Update={version:string;build:number;filename:string;size:number};
function DesktopSettings({desk}:Props) {
    const [busy,setBusy]=useState(false);
    const [offer,setOffer]=useState<Update>();
    const [notice,setNotice]=useState('');
    const [error,setError]=useState('');
    const run=async(action:'autostart'|'checkUpdate'|'downloadUpdate')=>{
        setBusy(true);
        setError('');
        setNotice('');
        try {
            if(action==='autostart') {
                const enabled=await invoke<boolean>('autostart',{enabled:!desk.info.autostart});
                desk.info={...desk.info,autostart:enabled};
                desk.changed();
                setNotice(enabled?'登录此账户时将打开工作台。':'已关闭登录时启动。');
            } else if(action==='checkUpdate') {
                const update=await invoke<Update|null>(action,{},45000);
                setOffer(update??undefined);
                if(!update) setNotice('已是当前渠道最新版本。');
            } else {
                await invoke(action,{},600000);
                setOffer(undefined);
                setNotice('下载完成，已验证签名和文件摘要。请在文件夹中手动安装。');
            }
        } catch {
            if(action!=='autostart') setOffer(undefined);
            setError(action==='autostart'?'无法更改登录项，请检查本机设置。':'更新不可用或校验失败，请核对发布渠道后重试。');
        } finally { setBusy(false); }
    };
    const {autostart,updates}=desk.info;
    return <section class="card stack">
        <Heading icon={Laptop} title="桌面应用">Foldreach 0.5.2 · {
            desk.info.platform === 'linux' ? 'Linux' : desk.info.platform === 'macos' ? 'macOS' : 'Windows'
        }</Heading>
        {autostart!==undefined && <label class="choice"><input type="checkbox" checked={autostart} disabled={busy}
            onChange={()=>void run('autostart')}/>登录当前账户时启动工作台</label>}
        {updates ? <div class="row wrap">
            <button disabled={busy} onClick={()=>void run('checkUpdate')}><RefreshCw size={16}/>检查更新</button>
            {offer && <button class="primary" disabled={busy} onClick={()=>void run('downloadUpdate')}><Download size={17}/>
                下载 {offer.version} · {(offer.size/1048576).toFixed(1)} MB</button>}</div> :
            <p>此安装包没有配置签名更新源。升级时请使用可信发布者提供的安装包。</p>}
        {error && <p role="alert" class="warning">{error}</p>}
        {(busy || notice) && <p role="status">{busy?'正在处理，请稍候…':notice}</p>}
    </section>;
}
function HistoryCard({desk}:Props) {
    const [count,setCount]=useState(6);
    const [confirm,setConfirm]=useState(false);
    const history=desk.book.history;
    const labels=new Map(desk.book.peers.map(peer=>[shortID(peer.key),peer.name]));
    const path={direct:'直连',relay:'中继',lan:'局域网',unknown:'加密连接'};
    return <section class="card stack">
        <Heading icon={History} title="连接记录">本机只保留最近 80 次会话的设备、时间、权限和连接方式。</Heading>
        {!history.length && <p>还没有连接记录</p>}
        {history.slice(0,count).map(item=>{
            const Icon=item.hosting?ArrowDownLeft:ArrowUpRight;
            return <div key={item.device+item.at} class="row entry">
                <Icon size={18}/><div class="grow"><b>{labels.get(item.device)||item.device}</b>
                    <p>{item.hosting?'共享本机':'访问对方'} · {accessName(item.mode)} · {path[item.path]}</p>
                    <small>{new Date(item.at).toLocaleString('zh-CN',{hour12:false})} · {item.seconds<60?item.seconds+' 秒':
                        Math.floor(item.seconds/60)+' 分 '+item.seconds%60+' 秒'}{item.ended==='interrupted'?' · 已中断':''}</small>
                </div></div>;
        })}
        {!!history.length && <div class="row wrap">
            {history.length>count && <button onClick={()=>setCount(count+10)}>更多记录</button>}
            <button class="quiet danger" onClick={()=>setConfirm(true)}><Trash2 size={16}/>清空记录</button></div>}
        {confirm && <Dialog title="清空本机记录？" close={()=>setConfirm(false)}>
            <p>同时清除 Foldreach 主机快捷入口。配对和授权将保留。</p>
            <button class="danger solid" onClick={()=>{setConfirm(false);void desk.clearHistory();}}>确认清空</button>
        </Dialog>}
    </section>;
}

export function Settings({desk}:Props) {
    const [backup,setBackup]=useState<Backup>();
    return <>
        {desk.info.host && <DesktopSettings desk={desk}/>}
        <section class="card stack">
            <Heading icon={ShieldCheck} title="设备身份" green>本机 {shortID(desk.book.identity.key)}</Heading>
            <details><summary>查看完整公钥指纹</summary>
                <p class="mono fingerprint">{fingerprint(desk.book.identity.key)}</p></details>
            <p>可加密备份本机身份和配对信息。备份不包含入站授权、服务密钥、网卡地址或连接记录。</p>
            <div class="row wrap">
                <button class="primary" onClick={()=>setBackup('save')} disabled={desk.changing}>
                    <Archive size={17}/>创建备份</button>
                <button disabled={!desk.book.pristine || desk.changing} onClick={()=>setBackup('restore')}>
                    <FolderOpen size={17}/>从备份恢复</button>
            </div>
            {!desk.book.pristine && <small>只能恢复到尚未使用的新设备簿。</small>}
        </section>
        <HistoryCard desk={desk}/>
        {backup && <RecoveryDialog desk={desk} mode={backup} close={()=>setBackup(undefined)}/>}
    </>;
}
