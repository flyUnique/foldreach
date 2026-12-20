import { Input } from './protocol';

const codes: Record<string,number> = {
    KeyA:0,KeyS:1,KeyD:2,KeyF:3,KeyH:4,KeyG:5,KeyZ:6,KeyX:7,KeyC:8,KeyV:9,KeyB:11,KeyQ:12,KeyW:13,KeyE:14,
    KeyR:15,KeyY:16,KeyT:17,Digit1:18,Digit2:19,Digit3:20,Digit4:21,Digit6:22,Digit5:23,Equal:24,Digit9:25,
    Digit7:26,Minus:27,Digit8:28,Digit0:29,BracketRight:30,KeyO:31,KeyU:32,BracketLeft:33,KeyI:34,KeyP:35,
    Enter:36,KeyL:37,KeyJ:38,Quote:39,KeyK:40,Semicolon:41,Backslash:42,Comma:43,Slash:44,KeyN:45,KeyM:46,
    Period:47,Tab:48,Space:49,Backquote:50,Backspace:51,Escape:53,MetaRight:54,MetaLeft:55,ShiftLeft:56,
    CapsLock:57,AltLeft:58,ControlLeft:59,ShiftRight:60,AltRight:61,ControlRight:62,NumpadDecimal:65,
    NumpadMultiply:67,NumpadAdd:69,NumLock:71,NumpadDivide:75,NumpadEnter:76,NumpadSubtract:78,NumpadEqual:81,
    Numpad0:82,Numpad1:83,Numpad2:84,Numpad3:85,Numpad4:86,Numpad5:87,Numpad6:88,Numpad7:89,Numpad8:91,Numpad9:92,
    F5:96,F6:97,F7:98,F3:99,F8:100,F9:101,F11:103,F10:109,F12:111,Insert:114,Home:115,PageUp:116,Delete:117,
    F4:118,End:119,F2:120,PageDown:121,F1:122,ArrowLeft:123,ArrowRight:124,ArrowDown:125,ArrowUp:126
};
type Key = {code:string;shiftKey?:boolean;ctrlKey?:boolean;altKey?:boolean;metaKey?:boolean};
export function keyEvent(event: Key, down: boolean): Input | undefined {
    if (!Object.hasOwn(codes,event.code)) return;
    const flags = (event.shiftKey ? 0x20000 : 0) | (event.ctrlKey ? 0x40000 : 0) |
        (event.altKey ? 0x80000 : 0) | (event.metaKey ? 0x100000 : 0);
    return {key:{_0:codes[event.code],_1:down,_2:flags}};
}

type Box = {width:number;height:number;left:number;top:number};
export type Pan = {x:number;y:number;zoom:number};
export type Pinch = {x:number;y:number;span:number};

/** Anchor a two-finger zoom to the original desktop point. Letterbox bars never become draggable content. */
export function transform(box: Box, width: number, height: number, previous: Pan, start: Pinch, next: Pinch): Pan {
    if (Math.min(width,height,box.width,box.height,start.span) <= 0) return previous;
    const zoom = Math.max(1,Math.min(5,previous.zoom*next.span/start.span));
    if (zoom === 1) return {zoom:1,x:0,y:0};
    const scale = Math.min(box.width/width,box.height/height)*zoom;
    function axis(size: number, actual: number, center: number, before: number, from: number, to: number): number {
        const limit = Math.max(0,(actual*scale-size)/2);
        if (!limit) return 0;
        const position = to-center-(from-center-before)*zoom/previous.zoom;
        return Math.max(-limit,Math.min(limit,position));
    }
    return {zoom,
        x:axis(box.width,width,box.left+box.width/2,previous.x,start.x,next.x),
        y:axis(box.height,height,box.top+box.height/2,previous.y,start.y,next.y)};
}
export function point(box: Box, width: number, height: number, x: number, y: number, clamp: boolean):
    [number,number]|undefined {
    if (Math.min(box.width,box.height,width,height) <= 0) return;
    const scale = Math.min(box.width/width,box.height/height);
    const u = (x-box.left-box.width/2)/(width*scale)+0.5;
    const v = (y-box.top-box.height/2)/(height*scale)+0.5;
    if (!clamp && (u<0 || u>1 || v<0 || v>1)) return;
    return [Math.max(0,Math.min(1,u)),Math.max(0,Math.min(1,v))];
}

export function splitText(value: string): string[] {
    const parts: string[] = [];
    let part = '';
    for (const c of value) {
        if (part.length + c.length > 64) { parts.push(part); part = ''; }
        part += c;
    }
    if (part) parts.push(part);
    return parts;
}
