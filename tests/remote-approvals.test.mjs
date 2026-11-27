import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';
import {parseHeartbeat} from '../packages/protocol/src/index.mjs';

async function setup(t){
  const dir=await mkdtemp(join(tmpdir(),'pygg-approvals-'));
  const deviceId=randomUUID(),other=randomUUID(),device=newCredential(),viewer=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:viewer.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const approval=(over={})=>({approvalId:randomUUID(),sessionKey:'a'.repeat(64),tool:'Bash',summary:'npm test',createdAt:clock.now,expiresAt:clock.now+300000,...over});
  const beat=async(extra={})=>(await call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],...extra})).json();
  const list=async()=>(await (await call('GET','/v1/devices',viewer.token)).json()).devices[0];
  const decide=(data,token=viewer.token)=>call('POST','/v1/approvals/decide',token,data);
  return {clock,deviceId,other,device,viewer,call,approval,beat,list,decide};
}

test('approval round trip: PC reports, phone decides once, PC receives the decision',async t=>{
  const s=await setup(t);const a=s.approval();
  assert.deepEqual((await s.beat({approvals:[a]})).decisions,[]);
  const listed=await s.list();
  assert.deepEqual(listed.approvals.map(x=>x.approvalId),[a.approvalId]);
  assert.equal(listed.approvals[0].summary,'npm test');
  // Devices cannot answer their own prompts; wrong device and unknown ids are refused.
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow'},s.device.token)).status,403);
  assert.equal((await s.decide({deviceId:s.other,approvalId:a.approvalId,behavior:'allow'})).status,404);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:randomUUID(),behavior:'allow'})).status,404);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'maybe'})).status,400);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow',extra:1})).status,400);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow'})).status,200);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'deny'})).status,409,'one decision only');
  assert.deepEqual((await s.list()).approvals,[],'decided approvals leave the phone list');
  // Re-sent while the PC still reports it waiting, gone once the PC stops reporting it.
  assert.deepEqual((await s.beat({approvals:[a]})).decisions,[{approvalId:a.approvalId,behavior:'allow'}]);
  assert.deepEqual((await s.beat({approvals:[a]})).decisions,[{approvalId:a.approvalId,behavior:'allow'}]);
  assert.deepEqual((await s.beat()).decisions,[]);
  // Audit keeps tool and answer, never the summary.
  const events=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events;
  const audit=events.find(e=>e.kind==='approval_decided');
  assert.equal(audit.behavior,'allow');assert.equal(audit.tool,'Bash');
  assert.ok(!JSON.stringify(events).includes('npm test'));
});

test('expired approvals cannot be decided and are not listed',async t=>{
  const s=await setup(t);const a=s.approval();
  await s.beat({approvals:[a]});
  s.clock.now+=300001;await s.beat({approvals:[a]});
  assert.deepEqual((await s.list()).approvals,[]);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow'})).status,404);
});

test('heartbeat approvals are validated strictly',async t=>{
  const base={protocol:1,deviceId:randomUUID(),name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  const a={approvalId:randomUUID(),sessionKey:'b'.repeat(64),tool:'Bash',summary:'ls',createdAt:1,expiresAt:2};
  assert.equal(parseHeartbeat({...base,approvals:[a]}).approvals.length,1);
  for(const bad of [{...a,summary:'x'.repeat(301)},{...a,summary:'a\nb'},{...a,tool:'rm -rf'},{...a,expiresAt:1+300001},{...a,extra:true},{...a,approvalId:'nope'}])
    assert.throws(()=>parseHeartbeat({...base,approvals:[bad]}));
  assert.throws(()=>parseHeartbeat({...base,approvals:Array.from({length:9},()=>({...a,approvalId:randomUUID()}))}));
  assert.throws(()=>parseHeartbeat({...base,approvals:[a,a]}),'duplicate ids');
  assert.throws(()=>parseHeartbeat({...base,away:{on:'yes',changedAt:1}}));
});

test('away switch: phone sets it, heartbeat returns it, a local PC change wins when newer',async t=>{
  const s=await setup(t);
  assert.deepEqual((await s.beat()).away,{on:false,changedAt:null});
  const r=await s.call('PUT','/v1/devices/away',s.viewer.token,{deviceId:s.deviceId,on:true});
  assert.equal(r.status,200);assert.equal((await r.json()).away.on,true);
  assert.equal((await s.beat()).away.on,true,'PC learns it from the heartbeat reply');
  assert.equal((await s.list()).away.on,true);
  assert.equal((await s.call('PUT','/v1/devices/away',s.device.token,{deviceId:s.deviceId,on:false})).status,403);
  assert.equal((await s.call('PUT','/v1/devices/away',s.viewer.token,{deviceId:s.other,on:false})).status,404);
  // User typed a prompt on the PC: the agent reports away off once.
  s.clock.now+=1000;
  assert.equal((await s.beat({away:{on:false,changedAt:s.clock.now}})).away.on,false);
  assert.equal((await s.list()).away.on,false);
  const kinds=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events.filter(e=>e.kind==='away_changed').map(e=>e.by);
  assert.deepEqual(kinds.sort(),['device','viewer']);
});

test('questions: answers must match the listed options exactly',async t=>{
  const s=await setup(t);
  const questions=[{question:'Which framework?',header:'Framework',multiSelect:false,options:[{label:'React',description:''},{label:'Vue',description:''}]},
    {question:'Which checks?',header:'',multiSelect:true,options:[{label:'Lint',description:''},{label:'Tests',description:''}]}];
  const a=s.approval({tool:'AskUserQuestion',summary:'',questions});
  await s.beat({approvals:[a]});
  assert.deepEqual((await s.list()).approvals[0].questions,questions);
  const decide=answers=>s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow',...(answers?{answers}:{})});
  assert.equal((await decide()).status,400,'a question needs answers');
  assert.equal((await decide({'Which framework?':'Svelte','Which checks?':'Lint'})).status,400,'unknown label');
  assert.equal((await decide({'Which framework?':'React, Vue','Which checks?':'Lint'})).status,400,'single choice');
  assert.equal((await decide({'Which framework?':'React'})).status,400,'every question');
  assert.equal((await decide({'Which framework?':'React','Which checks?':'Lint, Tests'})).status,200);
  assert.deepEqual((await s.beat({approvals:[a]})).decisions,[{approvalId:a.approvalId,behavior:'allow',answers:{'Which framework?':'React','Which checks?':'Lint, Tests'}}]);
  // Plain prompts take no answers; questions only on AskUserQuestion.
  const b=s.approval();await s.beat({approvals:[b]});
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:b.approvalId,behavior:'allow',answers:{x:'y'}})).status,400);
  assert.throws(()=>parseHeartbeat({protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],approvals:[{...b,questions}]}));
});

test('always allow: the phone picks one scope the PC offered and the PC gets it with the decision',async t=>{
  const s=await setup(t);
  const remember=[{scope:'session',label:'npm test … · this session'},{scope:'project',label:'npm test … · site'}];
  const a=s.approval({remember});
  await s.beat({approvals:[a]});
  assert.deepEqual((await s.list()).approvals[0].remember,remember,'the phone sees the PC\'s options');
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow',remember:'forever'})).status,400);
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'deny',remember:'session'})).status,400,'only with allow');
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:a.approvalId,behavior:'allow',remember:'project'})).status,200);
  assert.deepEqual((await s.beat({approvals:[a]})).decisions,[{approvalId:a.approvalId,behavior:'allow',remember:'project'}]);
  // A scope the PC did not offer is refused.
  const b=s.approval({remember:[remember[0]]});
  await s.beat({approvals:[b]});
  assert.equal((await s.decide({deviceId:s.deviceId,approvalId:b.approvalId,behavior:'allow',remember:'project'})).status,400);
  // Bad option lists are refused at the heartbeat.
  for(const bad of [[],[remember[0],remember[0]],[{scope:'forever',label:'x'}],[{scope:'session',label:'x'.repeat(161)}]]){
    assert.equal((await s.call('POST','/v1/devices/heartbeat',s.device.token,{protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],approvals:[s.approval({remember:bad})]})).status,400,JSON.stringify(bad));
  }
});
