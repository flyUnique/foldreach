import { keyEvent, point } from '../core/controls';
import { Input, Pointer } from '../core/protocol';

/** Bind only to the visible video. Losing focus releases every pressed button and physical key. */
export function bindControls(video: HTMLVideoElement, send: (input: Input) => void): () => void {
    const held = new Set<string>();
    let button: 'left'|'right'|undefined;
    let pointer: number|undefined;
    let last: [number,number] = [0,0];
    const controller = new AbortController();
    const signal = controller.signal;
    const mouse = (action: Pointer, [x,y] = last) => send({pointer:{_0:action,_1:x,_2:y}});
    function release(): void {
        if (button) mouse(button === 'left' ? 'leftUp' : 'rightUp');
        button = undefined;
        pointer = undefined;
        for (const code of held) {
            const up = keyEvent({code},false);
            if (up) send(up);
        }
        held.clear();
    }
    function position(event: MouseEvent,clamp: boolean): [number,number]|undefined {
        return point(video.getBoundingClientRect(),video.videoWidth,video.videoHeight,event.clientX,event.clientY,clamp);
    }
    video.addEventListener('pointerdown',event => {
        if (event.pointerType === 'touch' || button || !event.isPrimary || ![0,2].includes(event.button)) return;
        const pos = position(event,false);
        if (!pos) return;
        event.preventDefault();
        video.focus({preventScroll:true});
        video.setPointerCapture(event.pointerId);
        last = pos;
        pointer = event.pointerId;
        button = event.button === 2 ? 'right' : 'left';
        mouse(button === 'left' ? 'leftDown' : 'rightDown');
    },{signal});
    video.addEventListener('pointermove',event => {
        if (event.pointerType === 'touch' || !event.isPrimary || (button && event.pointerId !== pointer)) return;
        const pos = position(event,!!button);
        if (pos) { last = pos; mouse(button === 'left' ? 'drag' : 'move'); }
    },{signal});
    video.addEventListener('pointerup',event => {
        if (!button || event.pointerId !== pointer) return;
        last = position(event,true) ?? last;
        mouse(button === 'left' ? 'leftUp' : 'rightUp');
        button = undefined;
        pointer = undefined;
    },{signal});
    video.addEventListener('lostpointercapture',event => { if (pointer === event.pointerId) release(); },{signal});
    video.addEventListener('pointercancel',event => { if (pointer === event.pointerId) release(); },{signal});
    video.addEventListener('wheel',event => {
        const pos = position(event,false);
        if (!pos) return;
        event.preventDefault();
        mouse('move',pos);
        const delta = Math.round(-event.deltaY * (event.deltaMode === 1 ? 24 : 1));
        if (delta) send({scroll:{_0:Math.max(-1000,Math.min(1000,delta))}});
    },{passive:false,signal});
    for (const type of ['keydown','keyup'] as const) {
        video.addEventListener(type,event => {
            if (event.isComposing) return;
            if (event.key === 'Escape' && event.shiftKey) { video.blur(); return; }
            const down = type === 'keydown';
            const input = keyEvent(event,down);
            if (!input || (!down && !held.has(event.code))) return;
            event.preventDefault();
            if (down) held.add(event.code);
            else held.delete(event.code);
            send(input);
        },{signal});
    }
    video.addEventListener('blur',release,{signal});
    window.addEventListener('blur',release,{signal});
    return () => { release(); controller.abort(); };
}
