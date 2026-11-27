import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

// docs/51 §3: the relay stores phones' sealed pairing requests for one PC and hands them over once.
test('pairing mailbox: opaque, bounded, per PC, delivered once, expires with the QR',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-pair-'));
  const deviceId=randomUUID(),other=randomUUID(),device=newCredential(),device2=newCredential(),phone=newCredential(),phone2=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256},{deviceId:other,sha256:device2.sha256}],viewers:[{id:'phone',sha256:phone.sha256},{id:'phone2',sha256:phone2.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const req=n=>'AAAA'.repeat(8)+n;
  const post=(token,id=deviceId,request=req('a'))=>call('POST','/v1/pair/'+id,token,{request});
  const take=async(token=device.token)=>(await (await call('GET','/v1/devices/pairings',token)).json()).requests.map(r=>{assert.ok(['phone','phone2'].includes(r.viewerId));return r.request;});

  assert.equal((await post(device.token)).status,403,'only phones send requests');
  assert.equal((await call('GET','/v1/devices/pairings',phone.token)).status,403,'only the PC reads them');
  assert.equal((await post(phone.token,randomUUID())).status,404,'unknown PC');
  assert.equal((await call('POST','/v1/pair/'+deviceId,phone.token,{request:'not base64url!'})).status,400);
  assert.equal((await call('POST','/v1/pair/'+deviceId,phone.token,{request:req('a'),name:'x'})).status,400,'exact shape');
  assert.equal((await call('POST','/v1/pair/'+deviceId,phone.token,{request:'A'.repeat(2049)})).status,400,'bounded');

  assert.equal((await post(phone.token,deviceId,req('1'))).status,202);
  assert.equal((await post(phone.token,deviceId,req('2'))).status,202);
  assert.equal((await post(phone.token,deviceId,req('3'))).status,429,'two per phone');
  assert.equal((await post(phone2.token,deviceId,req('4'))).status,202);
  assert.equal((await post(phone2.token,deviceId,req('5'))).status,202);
  assert.equal((await post(phone2.token,deviceId,req('6'))).status,429,'four per PC');
  assert.equal((await post(phone.token,other,req('7'))).status,202);

  assert.deepEqual(await take(),[req('1'),req('2'),req('4'),req('5')]);
  assert.deepEqual(await take(),[],'delivered once');
  assert.deepEqual(await take(device2.token),[req('7')],'each PC only its own');

  await post(phone.token);clock.now+=5*60*1000;
  assert.deepEqual(await take(),[],'expired with the QR');
});

test('a connected PC gets one-time phone codes for its Add a phone QR',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-vcode-'));
  const deviceId=randomUUID(),device=newCredential(),phone=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:phone.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const sent=[];
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now,pushEnabled:true,sendPush:async(token,reason)=>{sent.push([token,reason]);return 'sent';}});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const post=(path,token,data)=>fetch(base+path,{method:'POST',headers:{...(token?{authorization:'Bearer '+token}:{}),'content-type':'application/json'},body:JSON.stringify(data??{})});
  assert.equal((await post('/v1/devices/viewer-code',phone.token)).status,403,'phones cannot mint codes');
  assert.equal((await post('/v1/devices/viewer-code')).status,401);
  const r=await (await post('/v1/devices/viewer-code',device.token)).json();
  assert.match(r.code,/^[a-f0-9]{64}$/);assert.equal(r.expiresAt,clock.now+5*60000);
  // The phone claims it once, like an administrator's code.
  const claim=await post('/v1/pairing/claim',null,{code:r.code});
  assert.equal(claim.status,200);const v=await claim.json();assert.equal(v.scope,'viewer');
  assert.equal((await post('/v1/pairing/claim',null,{code:r.code})).status,401,'once');
  assert.equal((await fetch(base+'/v1/devices',{headers:{authorization:'Bearer '+v.token}})).status,200);
  await post('/v1/devices/viewer-code',device.token);await post('/v1/devices/viewer-code',device.token);
  assert.equal((await post('/v1/devices/viewer-code',device.token)).status,429,'3 per 5 minutes');
  clock.now+=5*60000+1;
  assert.equal((await post('/v1/devices/viewer-code',device.token)).status,200);
  // Removing the phone on the PC signs it out; a PC cannot sign out logins it did not create.
  const del=(id,token)=>fetch(base+'/v1/devices/viewers/'+id,{method:'DELETE',headers:{authorization:'Bearer '+token}});
  assert.equal((await del(v.viewerId,phone.token)).status,403,'phones cannot');
  assert.equal((await del('paired-'+randomUUID(),device.token)).status,404);
  // Push (Cloud only): the phone is told before its login goes. The open-source relay has no push.
  const hasPush=await import('../apps/server/src/remote/push.mjs').then(()=>true,()=>false);
  const fcm='f'.repeat(40);
  assert.equal((await fetch(base+'/v1/push',{method:'PUT',headers:{authorization:'Bearer '+v.token,'content-type':'application/json'},body:JSON.stringify({token:fcm})})).status,hasPush?200:503);
  const out=await del(v.viewerId,device.token);
  assert.equal(out.status,200);assert.equal((await out.json()).notified,hasPush);
  assert.deepEqual(sent,hasPush?[[fcm,'signed_out']]:[]);
  assert.equal((await fetch(base+'/v1/devices',{headers:{authorization:'Bearer '+v.token}})).status,401,'phone signed out');
});
