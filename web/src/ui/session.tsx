import { useEffect, useRef, useState } from 'preact/hooks';
import { BadgeCheck, Check, Eye, Fingerprint, LoaderCircle, MonitorUp, MousePointer2, ShieldCheck } from 'lucide-preact';
import QRCode from 'qrcode';
import { encodeInvite, shortID } from '../core/protocol';
import { CopyText, Countdown, Heading, Props, SharingStart } from './common';
import { Incoming, SessionTools, ToolsButton } from './tools';
import type { Permissions } from '../workspace/session';
import { Options, accessName, routeName } from './devices';
import { Path, SystemLogin, Viewer } from './viewer';

export function InvitationView({desk}:Props) {
    const {invite,knownOnly,allowDeviceID} = desk.invitation!;
    const code = encodeInvite(invite);
    const qr = useRef<HTMLCanvasElement>(null);
    const ready = !!desk.standby?.active;
    useEffect(() => {
        if (qr.current) void QRCode.toCanvas(qr.current,code,{
            errorCorrectionLevel:'M',width:620,margin:4,color:{dark:'#151837',light:'#FFFFFF'}
        }).catch(() => {});
    },[code,ready]);
    return <div class="center"><section class="card stack session">
        <div class="row"><span class="tag on">{routeName(invite.route)}</span><span class="grow"/>
            <Countdown until={invite.expires*1000}/></div>
        <Heading title={ready ? '等待设备连接' : '正在开启邀请'} icon={MonitorUp}>
            {knownOnly ? '请让对方从「已配对设备」发起连接。' : '用另一台设备扫码，或通过可信方式传递配对码。'}
        </Heading>
        {ready && allowDeviceID && <div class="callout">
            请对方在同一协调服务输入设备 ID <b class="mono" data-device-id>{shortID(invite.key)}</b>
        </div>}
        {ready && !knownOnly && <>
            <canvas class="qr" aria-label="配对二维码" ref={qr}/><CopyText value={code}/>
        </>}
        {!ready && <div class="spinner"/>}
        <button class="danger" onClick={() => desk.stop()}>停止共享</button>
    </section></div>;
}

export function SessionView({desk}:Props) {
    const session = desk.session!;
    const [persist,setPersist] = useState(false);
    const [perms,setPerms]=useState<Permissions>({});
    const [tools,setTools]=useState(false);
    const open=()=>setTools(true);
    const {phase,hosting,automatic,requested,policy} = session;
    if (phase === 'login') return <SystemLogin session={session}/>;
    if (phase === 'live' && !hosting) return <Viewer session={session}/>;
    const verify = phase === 'verify' || phase === 'review';
    const control = requested === 'control';
    const title = verify ? '核对校验码' : phase === 'live' ? '正在共享桌面' : phase === 'opening' ? '正在连接设备' :
        phase === 'pending' ? automatic ? '正在复核授权' : '等待共享端批准' : '正在建立加密连接';
    return <div class="center"><section class="card stack session">
        <div class="row"><span class="tag">{hosting ? '控制端' : '共享端'} · {session.key ? shortID(session.key) : session.deviceID}</span>
            <span class="grow"/>
            {phase === 'live' && session.started != null
                ? <SharingStart since={session.started}/> : <Countdown until={session.deadline}/>}</div>
        <Heading title={title} icon={verify ? Fingerprint : phase === 'live' ? MonitorUp : ShieldCheck} green={phase === 'live'}>
            {verify ? '请确认两台设备上的 8 位校验码完全相同。' : session.retry && phase!=='live' ?
                '网络中断，正在重连 · 第 '+session.retry+' / 5 次' : routeName(session.route)}
        </Heading>
        {verify ? <>
            <div class="verify mono" aria-label="校验码">{session.code.slice(0,4)} {session.code.slice(4)}</div>
            {hosting ? <>
                <div class="row">{control ? <MousePointer2 size={18}/> : <Eye size={18}/>}{control ? '对方请求控制本机' : '对方请求仅查看'}</div>
                {phase === 'review' ? <>
                    {desk.info.portal ? <p>Wayland 仅支持本次查看。请在系统选择器中确认要共享的屏幕。</p> :
                        <label class="choice"><input type="checkbox" checked={persist} onChange={e => setPersist(e.currentTarget.checked)}/>
                        授权这台设备无人值守</label>}
                    {persist && <p class="caution">该设备下次连接无需确认，权限以这次批准为限。可随时在「已配对设备」撤销。</p>}
                    <Options value={perms} set={setPerms} mesh={persist && session.route.kind==='mesh'}
                        lan={persist && session.route.kind==='lan' && desk.info.discovery}
                        binding={desk.info.adapters?.[session.route.address]}
                        control={control && !!policy?.control} offered={session.offered}/>
                    {control && !policy?.control && <p>当前系统只支持查看。</p>}
                    <div class="row wrap">
                        <button class="primary grow" onClick={() => session.confirm('view',persist,perms)}><Eye size={18}/>仅查看</button>
                        {control && policy?.control && <button class="grow" onClick={() => session.confirm('control',persist,perms)}>
                            <MousePointer2 size={17}/>允许控制</button>}
                    </div></> : <p class="row"><LoaderCircle class="spin" size={16}/>等待对方核对</p>}
            </> : <button class="primary" onClick={() => session.confirm(requested)}><Check size={18}/>校验码一致，确认连接</button>}
            <button class="danger" onClick={() => session.decline()}>拒绝</button>
        </> : phase === 'live' ? <>
            <div class="callout row"><BadgeCheck size={20}/>{accessName(session.mode)} · <Path session={session}/></div>
            <p>{session.mode === 'control' ? '对方可以操作当前桌面。' : '对方只能查看画面。'}停止共享后将立即断开。</p>
            {session.tools?.audio && <div class="callout">正在共享系统声音</div>}
            {session.tools && <><Incoming session={session} open={open}/>
                <ToolsButton session={session} open={open}/>
                {tools && <SessionTools session={session} close={()=>setTools(false)}/>}</>}
            <button class="solid danger" onClick={() => session.stop()}>停止共享</button>
            {!desk.info.portal && (desk.granted > 0 || automatic) && <button onClick={() => void desk.pause(true)}>停止并暂停无人值守</button>}
        </> : <><div class="spinner"/><button onClick={() => session.stop()}>取消连接</button></>}
    </section></div>;
}
