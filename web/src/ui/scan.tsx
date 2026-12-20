import { useEffect, useRef } from 'preact/hooks';
import jsQR from 'jsqr';
import { ImagePlus, ScanLine } from 'lucide-preact';
import { ensure } from '../core/protocol';
import { Dialog } from './common';

function read(source: CanvasImageSource, width: number, height: number, bound: number): string | undefined {
    if (width <= 0 || height <= 0) return;
    const canvas = document.createElement('canvas');
    const scale = Math.min(1,bound/Math.max(width,height));
    canvas.width = Math.floor(width*scale);
    canvas.height = Math.floor(height*scale);
    const context = canvas.getContext('2d',{willReadFrequently:true})!;
    context.drawImage(source,0,0,canvas.width,canvas.height);
    const image = context.getImageData(0,0,canvas.width,canvas.height);
    return jsQR(image.data,image.width,image.height)?.data;
}

type Scanner = {onCode:(value:string)=>void;failed:()=>void};
export function Photo({onCode,failed}:Scanner) {
    const picker = useRef<HTMLInputElement>(null);
    async function choose(file?: File): Promise<void> {
        if (!file || !picker.current) return;
        picker.current.value = '';
        try {
            ensure(file.size <= 12*1024*1024 && ['image/jpeg','image/png','image/webp'].includes(file.type));
            const picture = await createImageBitmap(file);
            try {
                const code = read(picture,picture.width,picture.height,1800);
                ensure(code);
                if (picker.current) onCode(code);
            } finally { picture.close(); }
        } catch { if (picker.current) failed(); }
    }
    return <><input type="file" hidden ref={picker} aria-label="二维码图片" accept="image/png,image/jpeg,image/webp"
        onChange={event => void choose(event.currentTarget.files?.[0])}/>
        <button type="button" class="quiet" onClick={() => picker.current?.click()}><ImagePlus size={17}/>从图片识别</button></>;
}

export function Camera({onCode,failed,close}: Scanner & {close:()=>void}) {
    const video = useRef<HTMLVideoElement>(null);
    useEffect(() => {
        let active = true;
        let source: MediaStream|undefined;
        let timer: ReturnType<typeof setTimeout>;
        const cancel = () => {
            active = false;
            clearTimeout(timer);
            source?.getTracks().forEach(t => t.stop());
        };
        function capture() {
            const view = video.current;
            if (!active || !view) return;
            try {
                const code = read(view,view.videoWidth,view.videoHeight,960);
                if (code) { cancel(); onCode(code); return; }
            } catch { cancel(); failed(); return; }
            timer = setTimeout(capture,220);
        }
        async function start() {
            try {
                source = await navigator.mediaDevices.getUserMedia({video:{facingMode:{ideal:'environment'}},audio:false});
                if (!active || !video.current) { cancel(); return; }
                video.current.srcObject = source;
                await video.current.play();
                capture();
            } catch { if (active) { cancel(); failed(); } }
        }
        const hide = () => { if (document.hidden) { cancel(); close(); } };
        document.addEventListener('visibilitychange',hide);
        void start();
        return () => { cancel(); document.removeEventListener('visibilitychange',hide); };
    },[]);
    return <Dialog title="扫描配对码" close={close}>
        <div class="scan"><video muted playsInline ref={video}/><ScanLine size={80}/></div>
        <p>对准共享端的二维码。识别后请核对设备，再选择连接。</p>
        <button onClick={close}>取消</button>
    </Dialog>;
}
