'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const {Discovery,nameOf}=require('/source/lan.cjs');
const {addresses}=require('/source/network.cjs');
assert.ok(fs.existsSync('/.dockerenv'));
const lan=new Discovery();
const key=Buffer.alloc(32,58).toString('base64');
if(process.argv[2]==='advertise') {
    const [address]=addresses();
    lan.announce('fixture',address,nameOf(key));
    setTimeout(()=>lan.close(),20000);
    console.log('ready');
} else {
    (async()=>{
        const route={kind:'lan',address:'10.5.5.4'};
        try {
            const found=await lan.browse([{key,route}]);
            assert.equal(found.length,1);
            assert.ok(found[0][0]===nameOf(key) && found[0][1]!==route.address);
            assert.deepEqual(await lan.browse([{key:Buffer.alloc(32,43).toString('base64'),route}]),[]);
            console.log('PASS mDNS, separate hosts, matching public fingerprint only, changed address');
        } finally {lan.close();}
    })();
}
