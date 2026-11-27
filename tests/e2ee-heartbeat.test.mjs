import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';
import {parseEnvelope} from '../packages/protocol/src/index.mjs';

// docs/51 step 4: the relay carries the PC's sealed, signed box untouched and keeps only the skeleton.
test('sealed heartbeat and replies: shape-checked, passed through, readable only by the phone that asked',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-hb-'));
  const deviceId=randomUUID(),device=newCredential(),phone=newCredential(),other=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:phone.sha256},{id:'other',sha256:other.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const e2ee={epoch:7,seq:3,keys:[{id:'0123456789abcdef',ct:'K'.repeat(80)}],box:'B'.repeat(60000),sig:'S'.repeat(86)};
  const beat=extra=>call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],signed:true,trustedPhones:['0123456789abcdef'],...extra});

  assert.equal((await beat({e2ee})).status,200,'a sealed heartbeat over 64 KB is accepted');
  const listed=(await call('GET','/v1/devices',phone.token).then(r=>r.json())).devices[0];
  assert.deepEqual(listed.e2ee,e2ee,'the box reaches the phone byte for byte');
  for(const bad of [{...e2ee,sig:'S'.repeat(85)},{...e2ee,seq:0},{...e2ee,box:'not base64!'},{...e2ee,keys:[{id:'XYZ',ct:'K'.repeat(80)}]},{...e2ee,extra:1}]){
    assert.equal((await beat({e2ee:bad})).status,400,JSON.stringify(Object.keys(bad)));
  }
  assert.throws(()=>parseEnvelope({...e2ee,keys:Array.from({length:11},(_,i)=>({id:i.toString(16).padStart(16,'0'),ct:'K'.repeat(80)}))}));
  assert.ok([400,413].includes((await beat({e2ee:{...e2ee,box:'B'.repeat(200*1024)}})).status),'box size capped');

  // A sealed chat for a delivered transcript command, readable only by the phone that asked.
  await beat({e2ee,remoteControl:true,sessions:[{sessionKey:'a'.repeat(64),seq:1,status:'idle',lastKnownStatus:'idle',freshness:'observed',lastObservedAt:clock.now,source:'official_hook',pendingCount:0}]});
  const cmd={deviceId,commandId:randomUUID(),type:'transcript',createdAt:clock.now,expires:clock.now+120000,viewer:'ab'.repeat(32),ct:'Q'.repeat(120),sig:'S'.repeat(86)};
  assert.equal((await call('POST','/v1/commands',phone.token,cmd)).status,202);
  await call('GET','/v1/devices/commands',device.token);
  const sealed={commandId:cmd.commandId,sealed:'Z'.repeat(5000),sig:'T'.repeat(86)};
  assert.equal((await call('POST','/v1/devices/transcripts',device.token,{...sealed,messages:[]})).status,400,'no plaintext next to the seal');
  assert.equal((await call('POST','/v1/devices/transcripts',device.token,sealed)).status,200);
  assert.deepEqual(await call('GET','/v1/transcripts/'+cmd.commandId,phone.token).then(r=>r.json()),sealed);
  assert.equal((await call('GET','/v1/transcripts/'+cmd.commandId,other.token)).status,403);

  const diff={...cmd,commandId:randomUUID(),type:'diff'};
  assert.equal((await call('POST','/v1/commands',phone.token,diff)).status,202);
  await call('GET','/v1/devices/commands',device.token);
  const sd={commandId:diff.commandId,sealed:'D'.repeat(3000),sig:'U'.repeat(86)};
  assert.equal((await call('POST','/v1/devices/diffs',device.token,sd)).status,200);
  assert.deepEqual(await call('GET','/v1/diffs/'+diff.commandId,phone.token).then(r=>r.json()),sd);
});
