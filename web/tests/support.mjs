import { createServer } from 'node:http';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { once } from 'node:events';
import { chromium } from 'playwright-core';
import path from 'node:path';

export async function launch(options = {}) {
    const executablePath = [process.env.CHROME_PATH,'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        '/usr/bin/chromium','/usr/bin/google-chrome'].find(p => p && existsSync(p));
    return chromium.launch({executablePath,headless:true,...options});
}

export async function site() {
    const files = {'/':'text/html','/index.html':'text/html','/app.css':'text/css','/app.js':'text/javascript',
        '/icon.png':'image/png','/NOTICE.txt':'text/plain'};
    const server = createServer(async (req,res) => {
        const url = new URL(req.url,'http://localhost');
        if (!Object.hasOwn(files,url.pathname)) { res.writeHead(404); res.end(); return; }
        res.setHeader('Content-Type',files[url.pathname]);
        res.end(await readFile(path.resolve(import.meta.dirname,'../build',url.pathname === '/' ? 'index.html' : url.pathname.slice(1))));
    });
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    return {server,url:'http://127.0.0.1:'+server.address().port};
}
export const button = (page,name) => page.getByRole('button',{name,exact:true});
export async function shell(page,io,platform='linux',protocols) {
    let book = null;
    await page.exposeBinding('nativeRequest',async (_,data) => {
        if (data.op === 'info') return {host:platform === 'linux' || platform === 'windows',addresses:['192.168.10.40'],
            platform,camera:false,canControl:true,unlocked:true,protocols};
        if (data.op === 'readBook') return book;
        if (data.op === 'writeBook') { book = data.book; return null; }
        if (data.op === 'status') return;
        return io?.(data);
    });
    await page.addInitScript(() => {
        window.FoldreachNative = {
            async postMessage(payload) {
                const command = JSON.parse(payload);
                const reply = response => window.foldreachReceive(btoa(JSON.stringify({id:command.id,...response})));
                try { reply({ok:true,value:await window.nativeRequest(command)}); }
                catch { reply({ok:false,reason:'unavailable'}); }
            }
        };
    });
}
