import { Fault, Reason, ensure } from '../core/protocol';

const delays=[1000,2000,4000,8000,12000];

export function recoverable(active:{hosting:boolean;automatic:boolean;phase:string},
                            negotiated:boolean,error?:Reason):boolean {
    return !active.hosting && active.automatic && active.phase==='live' && negotiated && error==='network';
}

/** Only a brief network interruption of the same desktop may resume. A failed proof ends the sequence. */
export function nextAttempt(last:{retry:number;canRecover:boolean;started?:number},error?:Reason):number {
    const transient=error==='network' || error==='timeout' || error==='unavailable';
    if(!transient || (!last.canRecover && (!last.retry || last.started))) return 0;
    const prior=last.started && Date.now()-last.started>=120000 ? 0:last.retry;
    return prior<delays.length ? prior+1:0;
}

export async function waitToRetry(attempt:number,signal:AbortSignal,events:EventTarget=window) {
    ensure(!signal.aborted && Number.isInteger(attempt) && attempt>=1 && attempt<=delays.length,'closed');
    await new Promise<void>((resolve,reject)=>{
        const wake=()=>{
            clearTimeout(timer);
            events.removeEventListener('online',wake);
            signal.removeEventListener('abort',wake);
            if(signal.aborted) reject(new Fault('closed')); else resolve();
        };
        const timer=setTimeout(wake,delays[attempt-1]);
        events.addEventListener('online',wake,{once:true});
        signal.addEventListener('abort',wake,{once:true});
    });
}
