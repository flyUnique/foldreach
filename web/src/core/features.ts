import { Access, ensure, utf8 } from './protocol';

export const features = ['transfer','quality','display','audioPCM','reconnect'] as const;
export type Feature = typeof features[number];

/** Legacy or missing offers support none. Ignore future names without granting them. */
export function selectFeatures(raw: unknown): Feature[] {
    if (raw==null) return [];
    ensure(Array.isArray(raw) && raw.length<=16 && new Set(raw).size===raw.length &&
        raw.every(x=>typeof x==='string' && x.length>0 && utf8(x).length<=32));
    return features.filter(key=>raw.includes(key));
}

export function allowedFeatures(offered:readonly Feature[],mode:Access,automatic:boolean,display:boolean,audio:boolean):Feature[] {
    return offered.filter(key=>{
        switch(key){
        case 'quality':return true;
        case 'reconnect':return automatic;
        case 'display':return mode==='control' && display;
        case 'audioPCM':return mode==='control' && audio;
        case 'transfer':return mode==='control';
        }
    });
}
