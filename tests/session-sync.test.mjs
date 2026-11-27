import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {parseSessionSnapshot} from '../packages/protocol/src/session-snapshot.mjs';
import {createRelay} from '../apps/server/src/server.mjs';
import {sendHeartbeat} from './helpers/heartbeat.mjs';

test('agent session snapshot to authenticated device snapshot',async t=>{
  let now=1000;
  const deviceId=randomUUID();
  // What the native agent sends for a session waiting on an approval (native/agent/src/store.rs).
  const sessions=parseSessionSnapshot([{sessionKey:'a'.repeat(64),seq:2,status:'waiting_approval',lastKnownStatus:'waiting_approval',freshness:'observed',lastObservedAt:now,source:'official_hook',pendingCount:1}]);
  assert.equal(sessions[0].status,'waiting_approval');
  assert.equal(sessions[0].pendingCount,1);
  assert.throws(()=>parseSessionSnapshot([{...sessions[0],prompt:'secret'}]));
  const token='x'.repeat(32),relay=createRelay({token,now:()=>now});
  await new Promise(resolve=>relay.listen(0,'127.0.0.1',resolve));t.after(()=>new Promise(resolve=>relay.close(resolve)));
  const server='http://127.0.0.1:'+relay.address().port,providers=[{id:'claude-code',detected:false},{id:'codex',detected:false}];
  const send=(rows)=>sendHeartbeat({server,token,deviceId,name:'TEST',providers,sessions:rows});
  const list=async()=> (await (await fetch(server+'/v1/devices',{headers:{authorization:'Bearer '+token}})).json()).devices[0];
  await send(sessions);
  assert.equal((await list()).sessions[0].status,'waiting_approval');
  now+=60000;
  assert.equal((await list()).sessions[0].status,'unknown');
  now+=60000;await send(sessions);
  assert.equal((await list()).online,true);
  // Waiting for the user is a stable observed state: it stays valid while the device is online.
  assert.equal((await list()).sessions[0].freshness,'observed');
  assert.equal((await list()).sessions[0].status,'waiting_approval');
  // An activity state with no new event for 10 minutes becomes unknown, never completed.
  const running=[{...sessions[0],status:'running',lastKnownStatus:'running',pendingCount:0}];
  now+=10*60000;await send(running);
  assert.equal((await list()).sessions[0].freshness,'stale');
  assert.equal((await list()).sessions[0].status,'unknown');
  // More than 1 h after the last event, a stale session is no longer listed.
  now+=61*60000;await send(running);
  assert.deepEqual((await list()).sessions,[]);
  await send([]);
  assert.deepEqual((await list()).sessions,[]);
});
