import test from 'node:test';
import assert from 'node:assert/strict';
import {parseQuota,parseQuotas,freshQuota} from '../packages/protocol/src/quota.mjs';
import {parseHeartbeat} from '../packages/protocol/src/index.mjs';
import {randomUUID} from 'node:crypto';
test('quota contract is optional, bounded, and excludes account data',()=>{
  const q={provider:'codex',observedAt:1000,ordinaryUsageAllowed:null,windows:[{slot:'primary',usedPercent:80,windowMinutes:10080,resetsAt:2000000000}]};
  assert.deepEqual(parseQuota(q),q);
  assert.throws(()=>parseQuota({...q,email:'private@example.com'}));
  assert.throws(()=>parseQuota({...q,windows:[q.windows[0],q.windows[0]]}));
  assert.equal(freshQuota(q,{now:1000,deviceOnline:false}),undefined);
  assert.equal(freshQuota(q,{now:901000,deviceOnline:true}),q,'kept with its age');
  assert.equal(freshQuota(q,{now:6*3600000+1000,deviceOnline:true}),undefined);
  const h={protocol:1,deviceId:randomUUID(),name:'test',platform:'win32',providers:[{id:'claude-code',detected:false},{id:'codex',detected:true}],quota:q};
  assert.deepEqual(parseHeartbeat(h).quota,q);
});

test('every supported agent can report monthly or credit usage, bounded',()=>{
  const k={provider:'kiro',observedAt:1000,ordinaryUsageAllowed:null,windows:[{slot:'monthly',usedPercent:0,windowMinutes:43200,resetsAt:1796083200}]};
  assert.deepEqual(parseQuota(k),k);
  assert.throws(()=>parseQuota({...k,provider:'notepad'}));
  assert.throws(()=>parseQuota({...k,windows:[{...k.windows[0],slot:'hourly'}]}));
  assert.throws(()=>parseQuota({...k,windows:['primary','secondary','five_hour','seven_day','monthly'].map(slot=>({...k.windows[0],slot}))}));
  const both=[k,{...k,provider:'cursor'}];
  assert.equal(parseQuotas(both).length,2);
  assert.throws(()=>parseQuotas([k,k]),'one reading per agent');
});

test('monthly or credit readings stay visible longer, with their age',()=>{
  const k={provider:'kiro',observedAt:1000,ordinaryUsageAllowed:null,windows:[{slot:'monthly',usedPercent:3,windowMinutes:null,resetsAt:null}]};
  assert.equal(freshQuota(k,{now:1000+10*3600000,deviceOnline:true}),k,'10 h old monthly figure kept');
  assert.equal(freshQuota(k,{now:1000+8*86400000,deviceOnline:true}),undefined);
  const c={...k,provider:'claude-code',windows:[{slot:'five_hour',usedPercent:3,windowMinutes:300,resetsAt:null}]};
  assert.equal(freshQuota(c,{now:1000+7*3600000,deviceOnline:true}),undefined,'short windows still expire after 6 h');
});
