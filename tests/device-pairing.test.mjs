import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {DatabaseSync} from 'node:sqlite';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {Pairing} from '../apps/server/src/remote/pairing.mjs';
import {DevicePairing} from '../apps/server/src/remote/device-pairing.mjs';
import {devicePayload,deviceConnectionCode} from '../apps/server/src/remote/pairing-qr.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';

test('device grants are one-time, expiring, UUID-bound and revocable',()=>{
  const store=new RemoteStore(':memory:');
  try{
    const staticId=randomUUID(),p=new DevicePairing(store.db,{staticDeviceIds:[staticId]});
    const first=p.issue(1000);
    assert.equal(first.scope,'device');assert.match(first.code,/^[a-f0-9]{64}$/);
    assert.equal(p.claim(first.code,randomUUID(),first.expiresAt),null);
    const second=p.issue(2000),id=randomUUID();
    assert.equal(p.claim(second.code,'NOT-A-UUID',2001),null);
    assert.equal(p.claim(second.code,id.toUpperCase(),2001),null);
    assert.deepEqual(p.claim(second.code,staticId,2001),{error:'device_exists'});
    const result=p.claim(second.code,id,2001);
    assert.deepEqual(Object.keys(result).sort(),['deviceId','scope','token']);
    assert.equal(result.deviceId,id);assert.equal(result.scope,'device');assert.match(result.token,/^[a-f0-9]{64}$/);
    assert.equal(p.claim(second.code,randomUUID(),2002),null);
    const third=p.issue(3000);
    assert.deepEqual(p.claim(third.code,id,3001),{error:'device_exists'});
    assert.deepEqual(p.authenticate('Bearer '+result.token),{role:'device',id,tenant:null});
    assert.deepEqual([...p.allowed()].sort(),[staticId,id].sort());
    const dump=JSON.stringify(store.db.prepare('SELECT * FROM paired_devices').all())+JSON.stringify(store.db.prepare('SELECT * FROM device_grants').all());
    assert.ok(!dump.includes(result.token)&&!dump.includes(third.code));
    assert.ok(!JSON.stringify(p.list()).includes(result.token));
    assert.equal(p.revoke(id),true);assert.equal(p.revoke(id),false);
    assert.equal(p.authenticate('Bearer '+result.token),null);
    assert.deepEqual([...p.allowed()],[staticId]);
    assert.equal(p.cancelPending(),2);// third + never-claimed expired first
  }finally{store.close();}
});

test('device total (static + paired + pending) is bounded to 100',()=>{
  const store=new RemoteStore(':memory:');
  try{
    const p=new DevicePairing(store.db,{staticDeviceIds:Array.from({length:98},()=>randomUUID())});
    const a=p.issue(1000);p.issue(1000);
    assert.throws(()=>p.issue(1000),/device_limit/);
    assert.ok(p.claim(a.code,randomUUID(),1001).token);
    assert.throws(()=>p.issue(1002),/device_limit/);
    p.issue(1000+5*60*1000+1);// expired pending grants are released
  }finally{store.close();}
});

test('connection code and QR carry only the device grant and trusted origin',()=>{
  const code='b'.repeat(64),grant={code,scope:'device'};
  const json={version:1,kind:'device',origin:'https://sync.example.com',code};
  assert.deepEqual(JSON.parse(devicePayload('https://sync.example.com/',grant)),json);
  const text=deviceConnectionCode('https://sync.example.com',grant);
  assert.match(text,/^pygg-sync:1:[A-Za-z0-9_-]+$/);
  assert.deepEqual(JSON.parse(Buffer.from(text.slice(12),'base64url').toString('utf8')),json);
  assert.throws(()=>devicePayload('http://sync.example.com',grant));
  assert.throws(()=>devicePayload('https://sync.example.com',{code,scope:'viewer'}));
});

test('schema v4 database migrates to the current schema keeping data',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'pygg-device-'));t.after(()=>rm(dir,{recursive:true,force:true}));
  const path=join(dir,'state.sqlite');
  const old=new DatabaseSync(path);
  old.exec("CREATE TABLE devices(device_id TEXT PRIMARY KEY,last_seen INTEGER NOT NULL,heartbeat TEXT NOT NULL); CREATE TABLE paired_viewers(id TEXT PRIMARY KEY,hash TEXT NOT NULL UNIQUE,created_at INTEGER NOT NULL); INSERT INTO paired_viewers VALUES('paired-x','"+'c'.repeat(64)+"',1); PRAGMA user_version=4;");
  old.close();
  const store=new RemoteStore(path);
  try{
    assert.equal(store.db.prepare('PRAGMA user_version').get().user_version,14);
    assert.equal(store.db.prepare('SELECT count(*) AS n FROM paired_viewers').get().n,1);
    assert.equal(store.db.prepare('SELECT count(*) AS n FROM paired_devices').get().n,0);
  }finally{store.close();}
});

test('HTTP device claim enrolls the PC; heartbeat, listing and revocation without restart',async()=>{
  const store=new RemoteStore(':memory:');
  const staticId=randomUUID(),staticCred=newCredential(),viewer=newCredential();
  const devices=new DevicePairing(store.db,{staticDeviceIds:[staticId]});
  let now=10000;
  const relay=createRemoteRelay({enrollment:{version:1,devices:[{deviceId:staticId,sha256:staticCred.sha256}],viewers:[{id:'phone',sha256:viewer.sha256}]},store,now:()=>now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  const base='http://127.0.0.1:'+relay.address().port;
  const claim=(v,type='application/json')=>fetch(base+'/v1/devices/claim',{method:'POST',headers:{'content-type':type},body:JSON.stringify(v)});
  const beat=(token,deviceId)=>fetch(base+'/v1/devices/heartbeat',{method:'POST',headers:{authorization:'Bearer '+token,'content-type':'application/json'},body:JSON.stringify({protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]})});
  const view=path=>fetch(base+path,{headers:{authorization:'Bearer '+viewer.token}}).then(r=>r.json());
  try{
    const id=randomUUID(),code=devices.issue(now).code;
    assert.equal((await claim({code,deviceId:id},'text/plain')).status,415);
    assert.equal((await claim({code})).status,400);
    assert.equal((await claim({code,deviceId:id,extra:1})).status,400);
    assert.equal((await claim({code,deviceId:id.toUpperCase()})).status,400);
    assert.equal((await claim({code:'0'.repeat(64),deviceId:id})).status,401);
    const dup=await claim({code,deviceId:staticId});
    assert.equal(dup.status,409);assert.deepEqual(await dup.json(),{error:'device_exists'});
    const ok=await claim({code,deviceId:id});
    assert.equal(ok.status,200);
    const paired=await ok.json();
    assert.deepEqual(Object.keys(paired).sort(),['deviceId','scope','token']);
    assert.equal(paired.deviceId,id);assert.equal(paired.scope,'device');
    const replay=await claim({code,deviceId:randomUUID()});
    assert.equal(replay.status,401);assert.deepEqual(await replay.json(),{error:'invalid_or_expired_code'});
    const again=devices.issue(now).code;
    assert.equal((await claim({code:again,deviceId:id})).status,409);
    // Paired token authenticates heartbeat exactly like a static device.
    assert.equal((await beat(paired.token,randomUUID())).status,403);
    assert.equal((await beat(paired.token,id)).status,200);
    assert.equal((await beat(staticCred.token,staticId)).status,200);
    assert.equal((await fetch(base+'/v1/devices',{headers:{authorization:'Bearer '+paired.token}})).status,403);
    assert.deepEqual((await view('/v1/devices')).devices.map(d=>d.deviceId).sort(),[staticId,id].sort());
    assert.ok((await view('/v1/activity')).events.some(e=>e.deviceId===id));
    // Expired grant.
    const late=devices.issue(now).code;now+=5*60*1000;
    assert.equal((await claim({code:late,deviceId:randomUUID()})).status,401);
    // Revocation: token rejected, data removed, no restart.
    assert.equal(devices.revoke(id),true);
    assert.equal((await beat(paired.token,id)).status,401);
    assert.deepEqual((await view('/v1/devices')).devices.map(d=>d.deviceId),[staticId]);
    assert.ok(!(await view('/v1/activity')).events.some(e=>e.deviceId===id));
    assert.equal(store.db.prepare('SELECT count(*) AS n FROM devices WHERE device_id=?').get(id).n,0);
  }finally{await new Promise(r=>relay.close(r));store.close();}
});

test('device and viewer claims share a global rate limit',async()=>{
  const store=new RemoteStore(':memory:');
  const viewers=new Pairing(store.db);
  const relay=createRemoteRelay({enrollment:{version:1,devices:[],viewers:[]},store,now:()=>1000});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  const base='http://127.0.0.1:'+relay.address().port;
  const post=(path,v)=>fetch(base+path,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(v)});
  try{
    for(let i=0;i<30;i++)assert.equal((await post('/v1/devices/claim',{code:'1'.repeat(64),deviceId:randomUUID()})).status,401);
    for(let i=0;i<30;i++)assert.equal((await post('/v1/pairing/claim',{code:'1'.repeat(64)})).status,401);
    const code=viewers.issue(1000).code;
    assert.equal((await post('/v1/devices/claim',{code,deviceId:randomUUID()})).status,429);
    assert.equal((await post('/v1/pairing/claim',{code})).status,429);
  }finally{await new Promise(r=>relay.close(r));store.close();}
});
