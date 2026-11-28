import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {DevicePairing} from '../apps/server/src/remote/device-pairing.mjs';
import {Pairing} from '../apps/server/src/remote/pairing.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

// Optional tenant labels on PC and phone logins. Null (a self-hosted relay) keeps the
// single-owner behaviour; labelled logins see and command only their own tenant's PCs.
test('tenant labels separate PCs and phones; the null tenant behaves as before',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-tenants-'));
  const staticPc=randomUUID(),staticCred=newCredential(),admin=newCredential();
  const enrollment={version:1,devices:[{deviceId:staticPc,sha256:staticCred.sha256}],viewers:[{id:'admin',sha256:admin.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'r.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now,limitsFor:tenant=>tenant==='small'?{maxViewers:1}:{}});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{...(token?{authorization:'Bearer '+token}:{}),...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const devices=new DevicePairing(store.db,{staticDeviceIds:[staticPc]});
  // A PC per tenant, then a phone through that PC's "Add a phone" code.
  async function pcAndPhone(tenant){
    const deviceId=randomUUID(),code=devices.issue(clock.now,{tenant}).code;
    const pc=await call('POST','/v1/devices/claim',null,{code,deviceId}).then(r=>r.json());
    const viewerCode=await call('POST','/v1/devices/viewer-code',pc.token).then(r=>r.json());
    const phone=await call('POST','/v1/pairing/claim',null,{code:viewerCode.code}).then(r=>r.json());
    assert.ok(pc.token&&phone.token);
    return {deviceId,pc:pc.token,phone:phone.token,viewerId:phone.viewerId};
  }
  const a=await pcAndPhone('alpha'),b=await pcAndPhone('beta');
  const beat=(token,deviceId)=>call('POST','/v1/devices/heartbeat',token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]});
  for(const [tok,id] of [[a.pc,a.deviceId],[b.pc,b.deviceId],[staticCred.token,staticPc]])assert.equal((await beat(tok,id)).status,200);
  const list=async tok=>(await call('GET','/v1/devices',tok).then(r=>r.json())).devices.map(d=>d.deviceId).sort();
  assert.deepEqual(await list(a.phone),[a.deviceId]);
  assert.deepEqual(await list(b.phone),[b.deviceId]);
  assert.deepEqual(await list(admin.token),[staticPc],'the null tenant sees only unlabelled PCs');
  const events=async tok=>new Set((await call('GET','/v1/activity',tok).then(r=>r.json())).events.map(e=>e.deviceId));
  assert.deepEqual([...await events(a.phone)],[a.deviceId]);
  // Every phone → PC path refuses another tenant's PC as if it did not exist.
  assert.equal((await call('POST','/v1/commands',a.phone,{deviceId:b.deviceId,commandId:randomUUID(),type:'stop',managedId:randomUUID()})).status,404);
  assert.equal((await call('PUT','/v1/devices/away',a.phone,{deviceId:b.deviceId,on:true})).status,404);
  assert.equal((await call('POST','/v1/approvals/decide',a.phone,{deviceId:b.deviceId,approvalId:randomUUID(),behavior:'deny'})).status,404);
  assert.equal((await call('POST','/v1/pair/'+b.deviceId,a.phone,{request:'x'.repeat(32)})).status,404);
  assert.equal((await call('POST','/v1/pair/'+a.deviceId,a.phone,{request:'x'.repeat(32)})).status,202);
  // Phones a PC adds join that PC's tenant; per-tenant limits come from limitsFor.
  const smallPc=randomUUID(),small=await call('POST','/v1/devices/claim',null,{code:devices.issue(clock.now,{tenant:'small'}).code,deviceId:smallPc}).then(r=>r.json());
  assert.equal((await call('POST','/v1/devices/viewer-code',small.token)).status,200);
  assert.equal((await call('POST','/v1/devices/viewer-code',small.token)).status,409,'tenant "small" allows one phone');
  // Limits are per tenant: a full tenant does not block another.
  const pairing=new Pairing(store.db);
  assert.equal(pairing.list('alpha').length,1);
  assert.throws(()=>devices.issue(clock.now,{tenant:'bad tenant'}),/invalid tenant/);
  // Revocation scoped by tenant only removes that tenant's logins.
  assert.equal(devices.revoke(b.deviceId,{tenant:'alpha'}),false);
  assert.equal(pairing.revoke(b.viewerId,{tenant:'alpha'}),false);
  assert.equal(devices.revoke(b.deviceId,{tenant:'beta'}),true);
  assert.equal((await beat(b.pc,b.deviceId)).status,401);
  assert.equal((await call('GET','/v1/devices',b.phone)).status,401,'the phone that PC added goes with it (no other PC uses it)');
});
