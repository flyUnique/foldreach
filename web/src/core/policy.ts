import { Grant, Peer } from './book';
import { Route } from './protocol';

export interface Endpoint {
    route: Route;
    grants: Map<string,Grant>;
    allowed: Map<string,Grant>;
}

/** Without explicit adapter binding a grant is valid only on the original IP. Never choose across interfaces. */
export function endpoints(peers: readonly Peer[], local: string[], canControl: boolean,
                          adapters:Record<string,string>={}): Endpoint[] {
    const groups = new Map<string,Endpoint>();
    for (const {key,grant} of peers) {
        if (!grant) continue;
        let {route} = grant;
        if(route.kind==='lan' && grant.binding) {
            const next=local.filter(address=>adapters[address]===grant.binding);
            if(next.includes(route.address)) route=grant.route;
            else if(next.length===1) route={kind:'lan',address:next[0]};
            else continue;
        } else if (route.kind === 'lan' && !local.includes(route.address)) continue;
        const id = route.kind === 'lan' ? route.address : key;
        const group = groups.get(id) ?? {route,grants:new Map(),allowed:new Map()};
        group.grants.set(key,grant);
        group.allowed.set(key,canControl ? grant : {...grant,access:'view'});
        groups.set(id,group);
    }
    return [...groups.values()];
}
