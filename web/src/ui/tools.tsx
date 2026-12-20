import { useRef, useState } from 'preact/hooks';
import { AudioLines, Check, Clipboard, Copy, FileDown, FileUp, Settings2, VolumeX, X } from 'lucide-preact';
import { ensure, utf8 } from '../core/protocol';
import { Transfer, maxFile, maxText } from '../core/transfer';
import { Quality } from '../core/quality';
import { readFile, saveAs } from '../platform/files';
import type { Session } from '../workspace/session';
import { Countdown, Dialog } from './common';

const bytes=(n:number)=>n<1024?n+' B':n<1048576?(n/1024).toFixed(1)+' KB':(n/1048576).toFixed(1)+' MB';
const messages={sent:'已送达',cancelled:'传输已取消',damaged:'文件校验失败，已丢弃',busy:'请先完成上一次传输',timeout:'等待超时，传输已取消'};
type Active={session:Session};
function Transfers({session,transfer}:Active & {transfer:Transfer}) {
    const picker=useRef<HTMLInputElement>(null);
    const [text,setText]=useState('');
    const [note,setNote]=useState('');
    const [busy,setBusy]=useState(false);
    const {incoming,outgoing,received,status}=transfer;
    const prepare=async(file?:File)=>{
        setNote('');
        setBusy(true);
        try {
            const data=file?await readFile(file,maxFile):utf8(text);
            try {
                if(session.phase!=='live') return;
                ensure(file || data.length<=maxText);
                await transfer.offer(file?'file':'text',file?.name??'clipboard.txt',data,file?'move':'copy');
                if(session.phase!=='live') return;
                if(!file) setText('');
                else session.stagedFile=undefined;
            } finally { if(data.byteLength) data.fill(0); }
        } catch { setNote(file?'请选择名称有效、非空且不超过 32 MB 的文件。':'请发送 1 至 65,536 字节的文本。'); }
        finally { setBusy(false); }
    };
    const paste=async()=>{
        try {
            const value=await navigator.clipboard.readText();
            ensure(value.length && utf8(value).length<=maxText);
            setText(value);
            setNote('');
        } catch { setNote('请在输入框中手动粘贴，最多可发送 64 KB 文本。'); }
    };
    const save=async()=>{
        if(!received || busy) return;
        setBusy(true);
        try {
            if(received.type==='file') {
                if(!await saveAs(received.name,received.data,session.abort.signal)) return;
                setNote('已提交保存请求，请检查文件位置。');
            } else {
                await navigator.clipboard.writeText(new TextDecoder('utf-8',{fatal:true}).decode(received.data));
                setNote('已复制到本机剪贴板。');
            }
            if(transfer.received===received) transfer.dismiss();
        } catch { setNote(received.type==='file'?'保存未完成，请检查文件权限或更换浏览器。':'无法访问剪贴板，请长按或选中文本复制。'); }
        finally { setBusy(false); }
    };
    const receivedText=received?.type==='text'?new TextDecoder().decode(received.data):'';
    return <div class="stack transfer">
        {incoming && <div class="parcel stack">
            <b>对方希望发送{incoming.type==='file'?'文件':'文本'}</b>
            <p class="filename">{incoming.type==='file'?incoming.name+' · ':''}{bytes(incoming.size)}</p>
            {incoming.data?<progress value={incoming.bytes} max={incoming.size} aria-label="接收进度"/>:
                <small>确认后开始接收。保存到本机或写入剪贴板还需要你的操作。</small>}
            <div class="row wrap">
                {!incoming.data && <button class="primary grow" onClick={()=>transfer.accept()}><Check size={16}/>接收</button>}
                <button class="danger grow" onClick={()=>transfer.decline()}><X size={16}/>{incoming.data?'取消接收':'拒绝'}</button>
            </div>
        </div>}
        {received && <div class="parcel stack">
            <b>已接收并校验</b>
            {received.type==='text'?<textarea readOnly rows={4} value={receivedText} aria-label="收到的文本"/>:
                <p class="filename">{received.name} · {bytes(received.size)}</p>}
            <div class="row wrap"><button class="primary" disabled={busy} onClick={()=>void save()}>
                {received.type==='text'?<><Copy size={17}/>复制文本</>:<><FileDown size={17}/>另存为</>}</button>
                <button disabled={busy} onClick={()=>transfer.dismiss()}>丢弃</button></div>
        </div>}
        {outgoing?<div class="parcel stack">
            <b>{outgoing.accepted?'正在发送':'等待对方接收'}</b>
            <p class="filename">{outgoing.type==='text'?'文本':outgoing.name} · {bytes(outgoing.size)}</p>
            <progress value={outgoing.bytes} max={outgoing.size} aria-label="发送进度"/>
            <button onClick={()=>transfer.cancel()}>取消发送</button>
        </div>:<>
            <div class="row wrap"><h2 class="grow">文件与剪贴板</h2>
                <input ref={picker} aria-label="发送文件" type="file" hidden onChange={event=>{
                    const file=event.currentTarget.files?.[0];
                    event.currentTarget.value='';
                    if(file) void prepare(file);
                }}/>
                {!session.mobileFiles && <button disabled={busy} onClick={()=>picker.current?.click()}><FileUp size={17}/>选择文件</button>}</div>
            {session.mobileFiles && (session.stagedFile ?
                <div class="parcel stack"><p class="filename">{session.stagedFile.name} · {bytes(session.stagedFile.size)}</p>
                    <button onClick={()=>void prepare(session.stagedFile)} disabled={busy}><FileUp size={17}/>发送已选文件</button></div>:
                <small>发送文件前，请先在「已配对设备」选择文件，再连接并打开会话工具。</small>)}
            <textarea data-draft aria-label="要发送的文本" placeholder="粘贴或输入要发送的文本" value={text} rows={3} maxLength={maxText}
                autoComplete="off" spellcheck={false} onInput={e=>setText(e.currentTarget.value)}/>
            <div class="row wrap"><button data-paste-draft onClick={event=>{if(!event.defaultPrevented) void paste();}} disabled={busy}><Clipboard size={16}/>粘贴</button>
                <button class="primary grow" disabled={!text.length || busy} onClick={()=>void prepare()}>发送文本</button></div>
            <small>单个文件最多 32 MB，文本最多 64 KB。仅在你操作时读取或写入剪贴板。</small>
        </>}
        {(note||status) && <p role="status">{note||(status && messages[status])}</p>}
    </div>;
}

const profiles={auto:'自动调节',smooth:'流畅 · 720p',balanced:'均衡 · 1080p',sharp:'高清 · 1440p'};
export function SessionTools({session,close}:Active & {close:()=>void}) {
    const live=session.tools!;
    const s=session.stats;
    const metrics=[s.width && s.height && s.width+' × '+s.height,s.fps!=null && Math.round(s.fps)+' 帧/秒',
        s.latency!=null && s.latency+' ms',s.bitrate!=null && (s.bitrate/1e6).toFixed(2)+' Mbps',s.codec,
        s.hardware===true && '节能编解码'].filter(Boolean).join(' · ');
    return <Dialog title="会话工具" close={close}>
        {live.transfer && <Transfers session={session} transfer={live.transfer}/>}
        <div class="stack details">
            <h2>画面与网络</h2>
            {session.hosting && session.started != null &&
                <div class="row">共享时长<Countdown since={session.started}/></div>}
            {!session.hosting && live.has('quality') && <label>画质
                <select aria-label="画质" value={live.profile} onChange={event=>live.selectQuality(event.currentTarget.value as Quality)}>
                    {Object.entries(profiles).map(([value,name])=><option key={value} value={value}>{name}</option>)}
                </select></label>}
            {!session.hosting && live.count>1 && <label>显示器
                <select aria-label="显示器" disabled={live.switching || live.changingAudio} value={String(live.index)}
                    onChange={event=>live.selectDisplay(Number(event.currentTarget.value))}>
                    {Array.from({length:live.count},(_,i)=><option value={String(i)} key={i}>{i?'显示器 '+(i+1):'主显示器'}</option>)}
                </select></label>}
            {live.switching && <small role="status">正在切换显示器，输入已暂停。</small>}
            {!session.hosting && live.has('audioPCM') && <button disabled={live.changingAudio || live.switching}
                onClick={()=>void live.toggleSound()}>{live.audio?<><VolumeX size={17}/>关闭系统声音</>:<><AudioLines size={17}/>播放系统声音</>}</button>}
            {live.audioFailed && <small>当前无法获取系统声音。请检查共享端的输出设备与系统权限。</small>}
            <p class="row wrap"><span class="tag on">{session.relayed==null?'已加密':session.relayed?'中继':'直连'}</span>
                <span class="grow">{metrics||'正在统计连接质量…'}</span></p>
            {live.has('reconnect') && <small>网络短暂中断时自动重连。主动断开或撤销授权将结束会话。</small>}
        </div>
        <button class="danger" onClick={()=>session.stop()}>{session.hosting?'停止共享':'断开连接'}</button>
    </Dialog>;
}
export function ToolsButton({session,open}:Active & {open:()=>void}) {
    const {hosting,tools}=session;
    const pending=!!tools?.transfer?.incoming || !!tools?.transfer?.received;
    return <button class={hosting?'':'icon expandable'} aria-label="会话工具" onClick={open}>
        <Settings2 size={18}/>{hosting && '会话工具'}{pending && <span class="dot" aria-label="有待处理的传输"/>}
    </button>;
}
export function Incoming({session,open}:Active & {open:()=>void}) {
    const transfer=session.tools?.transfer;
    if(!transfer || (!transfer.received && (!transfer.incoming || transfer.incoming.data))) return null;
    return <button class="inbox" onClick={open}><FileDown size={16}/>
        {transfer.received?'传输完成，查看内容':'收到传输请求，查看详情'}</button>;
}
