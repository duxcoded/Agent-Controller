import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';
test('role scoped enrollment, bound identity and durable snapshots',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-remote-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const path=join(dir,'state.sqlite'),deviceId=randomUUID(),device=newCredential(),viewer=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:viewer.sha256}]};
  let now=1000;let store=new RemoteStore(path);
  const relay=createRemoteRelay({enrollment,store,now:()=>now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  const base='http://127.0.0.1:'+relay.address().port;
  const h={protocol:1,deviceId,name:'test',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  const post=(token,data)=>fetch(base+'/v1/devices/heartbeat',{method:'POST',headers:{authorization:'Bearer '+token,'content-type':'application/json'},body:JSON.stringify(data)});
  const get=token=>fetch(base+'/v1/devices',{headers:{authorization:'Bearer '+token}});
  try{
    assert.equal((await post(viewer.token,h)).status,403);
    assert.equal((await post(device.token,{...h,deviceId:randomUUID()})).status,403);
    assert.equal((await get(device.token)).status,403);
    assert.equal((await get('x'.repeat(64))).status,401);
    assert.equal((await post(device.token,h)).status,200);
    assert.equal((await (await get(viewer.token)).json()).devices[0].online,true);
    now+=60000;assert.equal((await (await get(viewer.token)).json()).devices[0].online,false);
  }finally{await new Promise(r=>relay.close(r));store.close();}
  store=new RemoteStore(path);try{assert.equal(store.list(new Set([deviceId]),now).length,1);store.prune(new Set(),now);assert.equal(store.list(new Set([deviceId]),now).length,0);}finally{store.close();}
});
