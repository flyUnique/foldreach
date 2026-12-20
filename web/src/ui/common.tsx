import type { ComponentChildren } from 'preact';
import { useEffect, useRef, useState } from 'preact/hooks';
import { Check, CheckCircle2, Clock3, Copy, Eye, LucideIcon, MousePointer2, X } from 'lucide-preact';
import { Access, Reason, errors, reason } from '../core/protocol';
import { Workbench } from '../workspace/workbench';

export type Props = { desk: Workbench };
export function act(desk: Workbench, run: () => void|Promise<void>): void {
    try { void Promise.resolve(run()).catch(error => desk.error(reason(error,'invalid'))); }
    catch (error) { desk.error(reason(error,'invalid')); }
}
export function Heading({title,icon: Icon,children,green = false}:
    {title:string;icon:LucideIcon;children?:ComponentChildren;green?:boolean}) {
    return <div class="row start"><span class={'tile'+(green?' green':'')}><Icon size={22}/></span>
        <div class="grow"><h2>{title}</h2>{children && <p>{children}</p>}</div></div>;
}
export function Mode({value,choose,grant = false,enabled = true}:
    {value:Access;choose:(m:Access)=>void;grant?:boolean;enabled?:boolean}) {
    return <div class="segments" role="group" aria-label="连接权限">
        <button type="button" aria-pressed={value === 'view'} onClick={() => choose('view')}><Eye size={17}/>仅查看</button>
        <button type="button" aria-pressed={value === 'control'} disabled={!enabled} onClick={() => choose('control')}>
            <MousePointer2 size={17}/>{grant ? '允许控制' : '请求控制'}</button></div>;
}
export function ErrorLine({error}:{error?:Reason}) {
    return error ? <p class="warning" role="alert">{errors[error]}</p> : null;
}
export function Notice({desk}:Props) {
    if (!desk.notice && !desk.failure) return null;
    return <div class={'notice row'+(desk.failure ? ' warn' : '')} role={desk.failure ? 'alert' : 'status'}>
        {!desk.failure && <CheckCircle2 size={19}/>}<span class="grow">{desk.failure ? errors[desk.failure] : desk.notice}</span>
        <button class="icon quiet" aria-label="关闭提示" onClick={() => desk.clearNotice()}><X size={18}/></button></div>;
}
export function Dialog({title,close,children}:{title:string;close:()=>void;children:ComponentChildren}) {
    const ref = useRef<HTMLDialogElement>(null);
    useEffect(() => {
        const element = ref.current!;
        element.showModal();
        return () => element.close();
    },[]);
    return <dialog ref={ref} aria-label={title} onCancel={event => { event.preventDefault(); close(); }}>
        <div class="row"><h2 class="grow">{title}</h2>
            <button class="icon" aria-label="关闭" onClick={close}><X size={19}/></button></div>
        <div class="stack">{children}</div></dialog>;
}
/** A ticking label on the shared screen would keep the entire capture pipeline awake. */
export function SharingStart({since}:{since:number}) {
    const start = new Date(since);
    return <time class="clock" dateTime={start.toISOString()}>
        <Clock3 size={15}/>{start.toTimeString().slice(0,8)} 开始
    </time>;
}
export function Countdown({until,since}:{until?:number;since?:number}) {
    const [time,setTime] = useState(Date.now());
    useEffect(() => {
        if (!until && !since) return;
        const timer = setInterval(() => setTime(Date.now()),until ? 500 : 1000);
        return () => clearInterval(timer);
    },[until,since]);
    if (!until && !since) return null;
    const s = Math.max(0,until ? Math.ceil((until-time)/1000) : Math.floor((time-since!)/1000));
    return <span class="clock"><Clock3 size={15}/>{String(Math.floor(s/60)).padStart(2,'0')}:{String(s%60).padStart(2,'0')}</span>;
}
export function CopyText({value,caption='复制配对码'}:{value:string;caption?:string}) {
    const [copied,set] = useState(false);
    const text = useRef<HTMLTextAreaElement>(null);
    useEffect(() => {
        if (!copied) return;
        const timer = setTimeout(() => set(false),1800);
        return () => clearTimeout(timer);
    },[copied]);
    async function copy() {
        try { await navigator.clipboard.writeText(value); set(true); }
        catch {
            text.current?.focus();
            text.current?.select();
            set(document.execCommand('copy'));
        }
    }
    return <div class="copy row">
        <textarea aria-label="本次配对码" readOnly rows={1} ref={text} value={value} onFocus={e => e.currentTarget.select()}/>
        <button onClick={copy}>{copied ? <Check size={17}/> : <Copy size={17}/>}{copied ? '已复制' : caption}</button></div>;
}
