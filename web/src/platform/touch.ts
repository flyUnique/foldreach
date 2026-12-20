import { Pan, Pinch, point, transform } from '../core/controls';
import { Input, Pointer } from '../core/protocol';

type TouchPoint = [number,number];
type Finger = {x:number;y:number;at:TouchPoint;button?:'left'|'right'};
type Gesture = {start:Pinch;previous:Pan;scrollY:number;action?:'scroll'|'zoom'};

function pair(touches: TouchList): Pinch {
    const [a,b] = [touches[0],touches[1]];
    return {x:(a.clientX+b.clientX)/2,y:(a.clientY+b.clientY)/2,
        span:Math.hypot(a.clientX-b.clientX,a.clientY-b.clientY)};
}

/** Touch gestures are local until a click, drag or scroll is clear. View-only clients can still zoom. */
export function bindTouch(video: HTMLVideoElement, send: ((input: Input) => void) | undefined,
                          magnified: (scale: number) => void) {
    const viewport = video.parentElement!;
    const controller = new AbortController();
    const options = {passive:false,signal:controller.signal};
    let hold: ReturnType<typeof setTimeout> | undefined;
    let finger: Finger | undefined;
    let gesture: Gesture | undefined;
    let pan: Pan = {x:0,y:0,zoom:1};

    const mouse = (action: Pointer, [x,y]: TouchPoint) => send?.({pointer:{_0:action,_1:x,_2:y}});
    const position = (x: number, y: number, clamp = false) =>
        point(video.getBoundingClientRect(),video.videoWidth,video.videoHeight,x,y,clamp);
    function release(tap = false): void {
        clearTimeout(hold);
        const last = finger;
        finger = undefined;
        if (!last) return;
        if (last.button) mouse(last.button === 'left' ? 'leftUp' : 'rightUp',last.at);
        else if (tap) { mouse('leftDown',last.at); mouse('leftUp',last.at); }
    }
    function cancel(): void {
        release();
        gesture = undefined;
    }
    function update(next: Pan): void {
        const changed = pan.zoom !== next.zoom;
        pan = next;
        video.style.transform = pan.zoom === 1 ? '' : `translate(${pan.x}px,${pan.y}px) scale(${pan.zoom})`;
        if (changed) magnified(pan.zoom);
    }
    function reset(): void {
        cancel();
        update({x:0,y:0,zoom:1});
    }
    function scale(factor:number):void {
        cancel();
        const rect=viewport.getBoundingClientRect();
        const center={x:rect.left+rect.width/2,y:rect.top+rect.height/2};
        const ratio=factor || Math.max(video.videoWidth/rect.width,video.videoHeight/rect.height)/pan.zoom;
        if(!Number.isFinite(ratio) || ratio<=0) return;
        update(transform(rect,video.videoWidth,video.videoHeight,pan,{...center,span:1},{...center,span:ratio}));
    }
    // The middle button only moves the local viewport. Never forward this drag as remote input.
    let mousePan:{pointer:number;start:Pinch;previous:Pan}|undefined;
    video.addEventListener('pointerdown',event=>{
        if(event.button!==1 || pan.zoom===1 || event.buttons!==4) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        mousePan={pointer:event.pointerId,start:{x:event.clientX,y:event.clientY,span:1},previous:pan};
        video.setPointerCapture(event.pointerId);
        video.style.cursor='grabbing';
    },{signal:controller.signal,capture:true});
    video.addEventListener('pointermove',event=>{
        if(!mousePan || event.pointerId!==mousePan.pointer) return;
        event.stopImmediatePropagation();
        update(transform(viewport.getBoundingClientRect(),video.videoWidth,video.videoHeight,
            mousePan.previous,mousePan.start,{x:event.clientX,y:event.clientY,span:1}));
    },{signal:controller.signal,capture:true});
    const endPan=()=>{mousePan=undefined;video.style.cursor='';};
    for(const event of ['pointerup','lostpointercapture','pointercancel','blur']) {
        video.addEventListener(event,endPan,{signal:controller.signal});
    }
    window.addEventListener('blur',endPan,{signal:controller.signal});
    video.addEventListener('touchstart',event => {
        event.preventDefault();
        cancel();
        const touches = event.targetTouches;
        if (touches.length === 2) {
            const start = pair(touches);
            gesture = {start,previous:pan,scrollY:start.y};
            return;
        }
        if (touches.length !== 1 || !send) return;
        const {clientX:x,clientY:y} = touches[0];
        const at = position(x,y);
        if (!at) return;
        video.focus({preventScroll:true});
        finger = {x,y,at};
        hold = setTimeout(() => {
            if (!finger || finger.button || document.hidden) return;
            finger.button = 'right';
            mouse('rightDown',finger.at);
        },525);
    },options);
    video.addEventListener('touchmove',event => {
        event.preventDefault();
        const touches = event.targetTouches;
        if (touches.length === 2 && gesture) {
            const next = pair(touches);
            const {start,previous} = gesture;
            if (!gesture.action) {
                if (previous.zoom > 1 || Math.abs(next.span-start.span) > Math.max(7,start.span*.06)) {
                    gesture.action = 'zoom';
                } else if (Math.abs(next.y-start.y) >= 8 && send) gesture.action = 'scroll';
                else return;
            }
            if (gesture.action === 'zoom') {
                update(transform(viewport.getBoundingClientRect(),video.videoWidth,video.videoHeight,previous,start,next));
            } else {
                const delta = next.y-gesture.scrollY;
                if (Math.abs(delta) < 6) return;
                const at = position(next.x,next.y,true);
                if (at) mouse('move',at);
                send?.({scroll:{_0:Math.max(-1000,Math.min(1000,Math.round(delta*3)))}});
                gesture.scrollY = next.y;
            }
        } else if (touches.length === 1 && finger) {
            const {clientX:x,clientY:y} = touches[0];
            if (!finger.button) {
                if (Math.hypot(x-finger.x,y-finger.y) < 7) return;
                clearTimeout(hold);
                finger.button = 'left';
                mouse('leftDown',finger.at);
            }
            finger.at = position(x,y,true) ?? finger.at;
            mouse(finger.button === 'left' ? 'drag' : 'move',finger.at);
        }
    },options);
    video.addEventListener('touchend',event => {
        event.preventDefault();
        release(!gesture && !event.targetTouches.length);
        gesture = undefined;
    },options);
    video.addEventListener('touchcancel',cancel,options);
    video.addEventListener('contextmenu',event => event.preventDefault(),options);
    video.addEventListener('resize',reset,options);
    video.addEventListener('blur',cancel,options);
    window.addEventListener('blur',cancel,options);
    const observer = new ResizeObserver(reset);
    observer.observe(viewport);
    return {reset,scale,close:() => {
        endPan();
        cancel();
        observer.disconnect();
        controller.abort();
        video.style.transform = '';
    }};
}
