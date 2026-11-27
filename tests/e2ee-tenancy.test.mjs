import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

// docs/51 step 5: a PC that requires signatures and names its phones is visible only to them;
// its name is not kept; switching on drops the plaintext the relay held.
test('tenancy and clean-up for signed PCs',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-ten-'));
  const deviceId=randomUUID(),device=newCredential(),mine=newCredential(),other=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'mine',sha256:mine.sha256},{id:'other',sha256:other.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const session=status=>({sessionKey:'a'.repeat(64),seq:1,status,lastKnownStatus:status,freshness:'observed',lastObservedAt:clock.now,source:'official_hook',pendingCount:0});
  const beat=extra=>call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'secret-pc-name',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],...extra});
  const devicesOf=async tok=>(await call('GET','/v1/devices',tok).then(r=>r.json())).devices.map(d=>d.deviceId);
  const activityOf=async tok=>(await call('GET','/v1/activity',tok).then(r=>r.json())).events;

  // Plaintext PC: everyone sees it, and its name is in the activity.
  await beat({sessions:[session('running')]});clock.now+=1000;
  await beat({sessions:[session('idle')]});
  assert.deepEqual(await devicesOf(other.token),[deviceId]);
  assert.ok(JSON.stringify(await activityOf(mine.token)).includes('secret-pc-name'));
  assert.equal((await call('POST','/v1/commands',mine.token,{deviceId,commandId:randomUUID(),type:'stop',managedId:randomUUID()})).status,403,'plaintext command queued or refused by Remote control');

  // Switches to signed and names one phone: old plaintext is gone, only that phone sees it.
  clock.now+=1000;
  assert.equal((await beat({signed:true,trustedPhones:['0123456789abcdef'],viewers:['mine'],sessions:[session('running')]})).status,200);
  assert.deepEqual(await devicesOf(mine.token),[deviceId]);
  assert.deepEqual(await devicesOf(other.token),[],'another phone on the relay does not see it');
  assert.deepEqual(await activityOf(other.token),[]);
  const kept=JSON.stringify(store.db.prepare('SELECT * FROM activity').all());
  assert.ok(!kept.includes('secret-pc-name'),'no PC name kept');
  assert.equal(store.db.prepare('SELECT count(*) AS n FROM commands').get().n,0,'old commands dropped');
  const signedCmd=extra=>({deviceId,commandId:randomUUID(),type:'decide',createdAt:clock.now,expires:clock.now+120000,viewer:'ab'.repeat(32),ct:'Q'.repeat(120),sig:'S'.repeat(86),...extra});
  assert.equal((await call('POST','/v1/commands',other.token,signedCmd())).status,404,'a phone that does not see the PC cannot send to it');
  assert.equal((await call('POST','/v1/commands',mine.token,signedCmd())).status,202);
  // Pairing stays open to every phone (that is how a new phone joins).
  assert.notEqual((await call('POST','/v1/pair/'+deviceId,other.token,{request:'x'})).status,404);

  // Older rows that still carry a name (written before names were dropped) are cleaned too.
  store.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(deviceId,clock.now,JSON.stringify({deviceName:'secret-pc-name',kind:'device_reconnected'}));
  clock.now+=1000;await beat({signed:true,trustedPhones:['0123456789abcdef'],viewers:['mine'],sessions:[session('idle')]});
  assert.ok(!JSON.stringify(store.db.prepare('SELECT * FROM activity').all()).includes('secret-pc-name'));
  // Without a phone list (a phone paired before relay logins were recorded): visible to all.
  clock.now+=1000;await beat({signed:true,trustedPhones:['0123456789abcdef'],sessions:[session('idle')]});
  assert.deepEqual(await devicesOf(other.token),[deviceId]);
  for(const bad of [['bad id'],Array(33).fill('x').map((x,i)=>x+i),['a','a']])assert.equal((await beat({signed:true,viewers:bad})).status,400);
});
