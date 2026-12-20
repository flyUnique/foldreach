#!/usr/bin/env node
'use strict';
// Install only the pinned public verification material. Refuse other fields, even when disabled.
const fs=require('node:fs');
const path=require('node:path');
const {createUpdater}=require('../release/update.cjs');
const {version,build}=require('../desktop/src/package.json');

const source=process.env.FOLDREACH_UPDATE_CONFIG || path.join(__dirname,'../release/update-config.json');
const output=process.argv[2];
if(!output || !fs.statSync(source).isFile() || fs.statSync(source).size>8192) throw Error('Invalid configuration');
let config;
try {
    config=JSON.parse(fs.readFileSync(source,'utf8'));
    if(!config || typeof config!=='object' || Array.isArray(config)) throw Error();
    const fields=Object.keys(config).sort().join(',');
    if(fields!=='' && fields!=='publicKey,url') throw Error();
    if(fields && !createUpdater({...config,version,build,directory:__dirname}).enabled) throw Error();
} catch {throw Error('Invalid update configuration. Supply {} or only the HTTPS url and publicKey.');}
fs.writeFileSync(output,JSON.stringify(config)+'\n',{mode:0o644,flag:'wx'});
