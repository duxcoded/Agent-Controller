import test from 'node:test';
import assert from 'node:assert/strict';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {Pairing} from '../apps/server/src/remote/pairing.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';
test('viewer grants are one-time, expiring and revocable',()=>{
  const store=new RemoteStore(':memory:');
  try{
    const p=new Pairing(store.db);
    const first=p.issue(1000);
    assert.equal(p.claim(first.code,first.expiresAt),null);
    const second=p.issue(2000);
    const result=p.claim(second.code,2001);
    assert.equal(result.scope,'viewer');
    assert.equal(p.claim(second.code,2002),null);
    assert.deepEqual(p.authenticate('Bearer '+result.token),{role:'viewer',id:result.viewerId,tenant:null});
    assert.ok(!JSON.stringify(p.list()).includes(result.token));
    assert.equal(p.revoke(result.viewerId),true);
    assert.equal(p.authenticate('Bearer '+result.token),null);
  }finally{store.close();}
});
test('HTTP pairing yields read-only token, revocation applies without restart',async()=>{
  const store=new RemoteStore(':memory:');
  const pairing=new Pairing(store.db),now=1000;
  const code=pairing.issue(now).code;
  const relay=createRemoteRelay({enrollment:{version:1,devices:[],viewers:[]},store,now:()=>now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  const base='http://127.0.0.1:'+relay.address().port;
  const claim=()=>fetch(base+'/v1/pairing/claim',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({code})});
  const get=token=>fetch(base+'/v1/devices',{headers:{authorization:'Bearer '+token}});
  try{
    const response=await claim();assert.equal(response.status,200);
    const paired=await response.json();
    assert.equal((await claim()).status,401);
    assert.equal((await get(paired.token)).status,200);
    const write=await fetch(base+'/v1/devices/heartbeat',{method:'POST',headers:{authorization:'Bearer '+paired.token,'content-type':'application/json'},body:'{}'});
    assert.equal(write.status,403);
    assert.equal(pairing.revoke(paired.viewerId),true);
    assert.equal((await get(paired.token)).status,401);
  }finally{await new Promise(r=>relay.close(r));store.close();}
});
