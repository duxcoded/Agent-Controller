import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

// docs/51 step 3: the relay forwards signed commands untouched and refuses plaintext for PCs that require signatures.
test('signed commands: opaque, forwarded exactly, plaintext refused for signed PCs',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-signed-'));
  const deviceId=randomUUID(),device=newCredential(),phone=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:phone.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const beat=extra=>call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],...extra});
  const env=(type,extra={})=>({deviceId,commandId:randomUUID(),type,createdAt:clock.now,expires:clock.now+120000,viewer:'ab'.repeat(32),ct:'Q'.repeat(120),sig:'S'.repeat(86),...extra});
  const send=v=>call('POST','/v1/commands',phone.token,v);

  assert.equal((await beat({signed:true,trustedPhones:['nothex']})).status,400,'trusted ids are short hex only');
  await beat({signed:true,trustedPhones:['0123456789abcdef']});
  assert.deepEqual((await call('GET','/v1/devices',phone.token).then(r=>r.json())).devices[0].trustedPhones,['0123456789abcdef'],'a phone can see whether it is still trusted');
  assert.equal((await call('GET','/v1/devices',phone.token).then(r=>r.json())).devices[0].signed,true,'phones learn the PC requires signatures');
  assert.equal((await send({deviceId,commandId:randomUUID(),type:'stop',managedId:randomUUID()})).status,409,'plaintext command refused');
  assert.equal((await call('PUT','/v1/devices/away',phone.token,{deviceId,on:true})).status,409,'unsigned Away refused');
  assert.equal((await call('POST','/v1/approvals/decide',phone.token,{deviceId,approvalId:randomUUID(),behavior:'allow'})).status,409,'unsigned decision refused');

  const d=env('decide');
  assert.equal((await send(d)).status,202,'decisions need no Remote control');
  assert.equal((await send(env('start'))).status,403,'run commands still need Remote control on');
  assert.equal((await send(env('stop',{sig:'S'.repeat(85)}))).status,400);
  assert.equal((await send(env('stop',{expires:clock.now+10*60000}))).status,400,'lifetime capped');
  assert.equal((await send({...env('stop'),prompt:'hi'})).status,400,'no plaintext fields');
  await beat({signed:true,remoteControl:true});
  const s=env('start');assert.equal((await send(s)).status,202);
  assert.equal((await send(s)).status,409,'duplicate id');

  const got=(await call('GET','/v1/devices/commands',device.token).then(r=>r.json())).commands;
  const strip=({signed,...v})=>v;
  assert.deepEqual(got,[d,s],'forwarded exactly as signed');
  assert.ok(!JSON.stringify(store.db.prepare('SELECT * FROM commands').all()).includes(d.ct),'ciphertext dropped once delivered');
});
