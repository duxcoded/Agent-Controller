import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID,createHmac} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {PROVIDERS} from '../packages/protocol/src/index.mjs';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay,turnFromEnv,TURN_ISSUES_PER_HOUR} from '../apps/server/src/remote/server.mjs';

// docs/remote-desktop/10: desk.open rides the signed-command path; the answer comes back sealed, once, to the phone that asked.
async function relay(t,{turn}={}){
  const dir=await mkdtemp(join(tmpdir(),'pygg-desk-'));
  const deviceId=randomUUID(),device=newCredential(),phone=newCredential(),other=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:phone.sha256},{id:'other',sha256:other.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const server=createRemoteRelay({enrollment,store,now:()=>clock.now,turn});
  await new Promise(r=>server.listen(0,'127.0.0.1',r));
  t.after(async()=>{server.closeAllConnections();await new Promise(r=>server.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+server.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const beat=extra=>call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:PROVIDERS.map(id=>({id,detected:id==='claude-code'})),signed:true,...extra});
  const env=(type,extra={})=>({deviceId,commandId:randomUUID(),type,createdAt:clock.now,expires:clock.now+30000,viewer:'ab'.repeat(32),ct:'Q'.repeat(120),sig:'S'.repeat(86),...extra});
  return {clock,store,call,beat,env,deviceId,device,phone,other};
}
const sealed=commandId=>({commandId,sealed:'Z'.repeat(200),sig:'S'.repeat(86)});

test('desk.open needs the Remote Desktop switch, not Remote control; the answer goes once to the sender',async t=>{
  const {call,beat,env,device,phone,other,clock}=await relay(t);
  await beat({remoteControl:true});
  assert.equal((await call('POST','/v1/commands',phone.token,env('desk.open'))).status,403,'Remote control alone does not allow remote desktop');
  await beat({remoteControl:false,remoteDesktop:true});
  const list=await call('GET','/v1/devices',phone.token).then(r=>r.json());
  assert.equal(list.devices[0].remoteDesktop,true,'phones see the switch');
  assert.equal((await beat({remoteDesktop:'yes'})).status,400,'boolean only');
  const open=env('desk.open');
  assert.equal((await call('POST','/v1/commands',phone.token,open)).status,202);
  assert.equal((await call('POST','/v1/devices/desk',device.token,sealed(open.commandId))).status,404,'not delivered yet');
  const got=(await call('GET','/v1/devices/commands',device.token).then(r=>r.json())).commands;
  assert.equal(got[0].type,'desk.open');
  // The phone is already waiting when the answer arrives (long-poll).
  const waiting=call('GET','/v1/desk/'+open.commandId,phone.token);
  await new Promise(r=>setTimeout(r,50));
  assert.equal((await call('POST','/v1/devices/desk',device.token,{...sealed(open.commandId),sealed:'Z'.repeat(60000)})).status,400,'size bound');
  assert.equal((await call('POST','/v1/devices/desk',device.token,sealed(open.commandId))).status,200);
  assert.equal((await call('POST','/v1/devices/desk',device.token,sealed(open.commandId))).status,404,'the first answer counts');
  const r=await waiting;assert.equal(r.status,200);assert.deepEqual(await r.json(),sealed(open.commandId));
  assert.equal((await call('GET','/v1/desk/'+open.commandId,other.token)).status,403,'only the phone that asked');
  // Handed over once: a second read waits, then finds nothing.
  clock.now+=1000;
  const again=await call('GET','/v1/desk/'+open.commandId,phone.token);
  assert.equal(again.status,404);
});

test('desk.open is rate limited and a stale answer is refused',async t=>{
  const {call,beat,env,device,phone,clock}=await relay(t);
  await beat({remoteDesktop:true});
  for(let i=0;i<6;i++)assert.equal((await call('POST','/v1/commands',phone.token,env('desk.open'))).status,202);
  assert.equal((await call('POST','/v1/commands',phone.token,env('desk.open'))).status,429);
  assert.equal((await call('POST','/v1/commands',phone.token,env('desk.close'))).status,202,'close is not limited by the open budget');
  const cmds=(await call('GET','/v1/devices/commands',device.token).then(r=>r.json())).commands;
  clock.now+=61000;await beat({remoteDesktop:true});
  assert.equal((await call('POST','/v1/devices/desk',device.token,sealed(cmds[0].commandId))).status,404,'too late for the phone');
  await beat({remoteDesktop:false});
  assert.equal((await call('POST','/v1/commands',phone.token,env('desk.open'))).status,403,'switch off');
});

test('TURN credentials: coturn REST format, only with Remote Desktop on, budgeted',async t=>{
  const secret='s'.repeat(32);
  const {call,beat,device,phone,clock}=await relay(t,{turn:{secret,urls:['turn:203.0.113.5:3478?transport=udp'],ttlMs:3600000}});
  assert.equal((await call('POST','/v1/turn',phone.token)).status,403,'no PC with Remote Desktop');
  assert.equal((await call('POST','/v1/devices/turn',phone.token)).status,403,'wrong scope');
  await beat({remoteDesktop:true});
  const c=await call('POST','/v1/turn',phone.token).then(r=>r.json());
  const [exp,id]=c.username.split(':');
  assert.equal(Number(exp),Math.floor((clock.now+3600000)/1000));
  assert.match(id,/^[0-9a-f]{16}$/);
  assert.equal(c.password,createHmac('sha1',secret).update(c.username).digest('base64'));
  assert.deepEqual(c.urls,['turn:203.0.113.5:3478?transport=udp']);
  clock.now+=5000;
  const c2=await call('POST','/v1/turn',phone.token).then(r=>r.json());
  assert.equal(c2.username.split(':')[1],id,'stable id per device, so coturn quotas add up');
  const pc=await call('POST','/v1/devices/turn',device.token).then(r=>r.json());
  assert.notEqual(pc.username.split(':')[1],id);
  for(let i=2;i<TURN_ISSUES_PER_HOUR;i++)assert.equal((await call('POST','/v1/turn',phone.token)).status,200);
  assert.equal((await call('POST','/v1/turn',phone.token)).status,429);
});

test('TURN off without configuration; configuration is validated',async t=>{
  const {call,beat,phone}=await relay(t);
  await beat({remoteDesktop:true});
  assert.equal((await call('POST','/v1/turn',phone.token)).status,503);
  assert.equal(turnFromEnv({}),null);
  assert.throws(()=>turnFromEnv({PYGG_TURN_SECRET:'short',PYGG_TURN_URLS:'turn:a:3478'}));
  assert.throws(()=>turnFromEnv({PYGG_TURN_SECRET:'x'.repeat(32),PYGG_TURN_URLS:'http://evil'}));
  assert.equal(turnFromEnv({PYGG_TURN_SECRET:'x'.repeat(32),PYGG_TURN_URLS:'turn:203.0.113.5:3478?transport=udp, turn:203.0.113.5:3478?transport=tcp'}).urls.length,2);
});
