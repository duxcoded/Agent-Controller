import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore,ACTIVITY_PER_DEVICE} from '../apps/server/src/remote/store.mjs';
import {DevicePairing} from '../apps/server/src/remote/device-pairing.mjs';
import {Pairing} from '../apps/server/src/remote/pairing.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

// Relay fixes from the 2026-11-28 review: removing a PC, phones shared by PCs, claim limits per
// client, chat for every agent a phone can run, and per-PC activity.
const providers=[{id:'claude-code',detected:true},{id:'codex',detected:false}];
async function rig(t,{enrollment={version:1,devices:[],viewers:[]},sendPush=null}={}){
  const dir=await mkdtemp(join(tmpdir(),'pygg-audit-'));
  const clock={now:1_800_000_000_000};
  const store=new RemoteStore(join(dir,'r.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now,sendPush});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data,headers={})=>fetch(base+path,{method,headers:{...(token?{authorization:'Bearer '+token}:{}),...(data?{'content-type':'application/json'}:{}),...headers},body:data?JSON.stringify(data):undefined});
  const devices=new DevicePairing(store.db,{staticDeviceIds:enrollment.devices.map(d=>d.deviceId)});
  async function pc(tenant=null){
    const deviceId=randomUUID();
    const r=await call('POST','/v1/devices/claim',null,{code:devices.issue(clock.now,{tenant}).code,deviceId}).then(r=>r.json());
    return {deviceId,token:r.token};
  }
  async function phoneOf(p){
    const vc=await call('POST','/v1/devices/viewer-code',p.token).then(r=>r.json());
    const r=await call('POST','/v1/pairing/claim',null,{code:vc.code}).then(r=>r.json());
    return {viewerId:r.viewerId,token:r.token};
  }
  const beat=(p,extra={})=>call('POST','/v1/devices/heartbeat',p.token,{protocol:1,deviceId:p.deviceId,name:'pc',platform:'win32',providers,...extra});
  return {clock,store,devices,call,pc,phoneOf,beat};
}

test('Disconnect: a PC deletes its own login, everything kept for it goes, and it can connect again',async t=>{
  const pushed=[];
  const r=await rig(t,{sendPush:async(token,reason)=>{pushed.push(reason);return 'sent';}});
  const a=await r.pc(),phone=await r.phoneOf(a);
  await r.beat(a,{signed:true,trustedPhones:['0123456789abcdef'],viewers:[phone.viewerId]});
  // Leave something in every table the relay keeps per PC.
  r.store.db.prepare("INSERT INTO device_away VALUES(?,1,?,'x')").run(a.deviceId,r.clock.now);
  r.store.db.prepare('INSERT INTO offline_notices VALUES(?,?)').run(a.deviceId,r.clock.now);
  r.store.db.prepare("INSERT INTO approval_decisions(approval_id,device_id,behavior,decided_by,decided_at) VALUES(?,?,'allow','x',?)").run(randomUUID(),a.deviceId,r.clock.now);
  r.store.db.prepare("INSERT INTO commands(command_id,device_id,viewer_id,type,created_at,expires_at) VALUES(?,?,'x','stop',?,?)").run(randomUUID(),a.deviceId,r.clock.now,r.clock.now+60000);
  r.store.db.prepare("INSERT INTO pair_requests(device_id,viewer_id,request,created_at) VALUES(?,'x','r',?)").run(a.deviceId,r.clock.now);
  const unused=await r.call('POST','/v1/devices/viewer-code',a.token).then(x=>x.json());
  r.store.db.prepare('INSERT INTO push_registrations VALUES(?,?,?,?,?,?)').run(phone.viewerId,'t'.repeat(40),r.clock.now+86400000,0,0,0);
  assert.equal((await r.call('DELETE','/v1/devices/self',phone.token)).status,403,'phones cannot use it');
  const res=await r.call('DELETE','/v1/devices/self',a.token);
  assert.equal(res.status,200);assert.deepEqual(await res.json(),{revoked:true});
  // Push is Cloud-only (push.mjs is not in the open-source tree).
  if(await import('../apps/server/src/remote/push.mjs').then(()=>true,()=>false))assert.deepEqual(pushed,['signed_out'],'the phone only this PC used is told, then signed out');
  for(const t of ['paired_devices','devices','activity','commands','pair_requests','approval_decisions','device_away','offline_notices'])
    assert.equal(r.store.db.prepare(`SELECT count(*) AS n FROM ${t} WHERE device_id=?`).get(a.deviceId).n,0,t);
  assert.equal(r.store.db.prepare('SELECT count(*) AS n FROM viewer_grants').get().n,0,'its unused phone code is cancelled');
  assert.equal((await r.call('POST','/v1/pairing/claim',null,{code:unused.code})).status,401);
  assert.equal((await r.call('GET','/v1/devices',phone.token)).status,401);
  assert.equal((await r.call('DELETE','/v1/devices/self',a.token)).status,401,'a second call: already gone');
  // The same PC connects again with a new code (was 409 device_exists before).
  const again=await r.call('POST','/v1/devices/claim',null,{code:r.devices.issue(r.clock.now).code,deviceId:a.deviceId});
  assert.equal(again.status,200);
  // A PC from the enrollment file cannot delete itself.
  const staticId=randomUUID(),cred=newCredential();
  const s=await rig(t,{enrollment:{version:1,devices:[{deviceId:staticId,sha256:cred.sha256}],viewers:[]}});
  assert.equal((await s.call('DELETE','/v1/devices/self',cred.token)).status,409);
});

test('a phone two PCs trust stays signed in when one PC removes it or is removed',async t=>{
  const r=await rig(t);
  const a=await r.pc('acct'),b=await r.pc('acct');
  const shared=await r.phoneOf(a),onlyA=await r.phoneOf(a);
  const signed=viewers=>({signed:true,trustedPhones:['0123456789abcdef'],viewers});
  await r.beat(a,signed([shared.viewerId,onlyA.viewerId]));
  await r.beat(b,signed([shared.viewerId]));
  // PC A removes the shared phone: PC B still lists it, so the login stays.
  const kept=await r.call('DELETE','/v1/devices/viewers/'+shared.viewerId,a.token);
  assert.deepEqual(await kept.json(),{revoked:false,usedByAnotherPc:true});
  assert.equal((await r.call('GET','/v1/devices',shared.token)).status,200);
  // PC A removes the phone only it uses: signed out as before.
  assert.equal((await r.call('DELETE','/v1/devices/viewers/'+onlyA.viewerId,a.token).then(x=>x.json())).revoked,true);
  assert.equal((await r.call('GET','/v1/devices',onlyA.token)).status,401);
  // PC A is removed: the shared phone keeps working with PC B.
  assert.equal((await r.call('DELETE','/v1/devices/self',a.token)).status,200);
  const list=await r.call('GET','/v1/devices',shared.token).then(x=>x.json());
  assert.deepEqual(list.devices.map(d=>d.deviceId),[b.deviceId]);
  // A PC that sends no phone list (older or unsigned app) may be used by any phone: nothing is signed out.
  const c=await r.pc('other'),d=await r.pc('other'),p=await r.phoneOf(c);
  await r.beat(c,signed([p.viewerId]));await r.beat(d);
  assert.equal((await r.call('DELETE','/v1/devices/self',c.token)).status,200);
  assert.equal((await r.call('GET','/v1/devices',p.token)).status,200);
});

test('claims are limited per client, so one client cannot block pairing for others',async t=>{
  const r=await rig(t);
  const claim=ip=>r.call('POST','/v1/pairing/claim',null,{code:'1'.repeat(64)},{'x-real-ip':ip});
  for(let i=0;i<60;i++)assert.equal((await claim('203.0.113.7')).status,401);
  assert.equal((await claim('203.0.113.7')).status,429);
  assert.equal((await claim('198.51.100.9')).status,401,'another client is not blocked');
  // Behind a proxy that appends to X-Forwarded-For, the last address is the client.
  assert.equal((await r.call('POST','/v1/pairing/claim',null,{code:'1'.repeat(64)},{'x-forwarded-for':'1.2.3.4, 203.0.113.7'})).status,429);
});

test('chat and continue work for every agent a phone can run (plaintext PCs)',async t=>{
  const r=await rig(t);
  const a=await r.pc(),phone=await r.phoneOf(a);
  const s=(key,provider)=>({sessionKey:key.repeat(64),seq:1,status:'idle',lastKnownStatus:'idle',freshness:'observed',lastObservedAt:r.clock.now,source:'official_hook',pendingCount:0,provider,host:'terminal'});
  await r.beat(a,{sessions:[s('a','codex'),s('b','cursor')]});
  const send=key=>r.call('POST','/v1/commands',phone.token,{deviceId:a.deviceId,commandId:randomUUID(),type:'transcript',sessionKey:key.repeat(64)});
  assert.equal((await send('a')).status,202,'Codex chat');
  assert.equal((await send('b')).status,404,'an agent a phone cannot run');
});

test('activity is kept per PC: a busy PC does not push out another PC\'s history',async t=>{
  const r=await rig(t);
  const busy=await r.pc('one'),quiet=await r.pc('two'),viewer=await r.phoneOf(quiet);
  await r.beat(quiet);
  const quietRows=r.store.db.prepare('SELECT count(*) AS n FROM activity WHERE device_id=?').get(quiet.deviceId).n;
  assert.ok(quietRows>0);
  const ins=r.store.db.prepare("INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,'{\"kind\":\"device_reconnected\"}')");
  r.store.db.exec('BEGIN');for(let i=0;i<ACTIVITY_PER_DEVICE+3000;i++)ins.run(busy.deviceId,r.clock.now);r.store.db.exec('COMMIT');
  r.clock.now+=1000;await r.beat(busy);
  assert.equal(r.store.db.prepare('SELECT count(*) AS n FROM activity WHERE device_id=?').get(busy.deviceId).n,ACTIVITY_PER_DEVICE);
  assert.equal(r.store.db.prepare('SELECT count(*) AS n FROM activity WHERE device_id=?').get(quiet.deviceId).n,quietRows,'the quiet PC keeps its rows');
  const feed=await r.call('GET','/v1/activity',viewer.token).then(x=>x.json());
  assert.ok(feed.events.length>0&&feed.events.every(e=>e.deviceId===quiet.deviceId),'newer rows of other tenants do not hide this phone\'s');
});
