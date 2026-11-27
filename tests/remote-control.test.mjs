import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {newCredential} from '../apps/server/src/remote/auth.mjs';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
import {createRemoteRelay} from '../apps/server/src/remote/server.mjs';
import {parseHeartbeat,parseCommandRequest} from '../packages/protocol/src/index.mjs';

async function setup(t){
  const dir=await mkdtemp(join(tmpdir(),'pygg-control-'));
  const deviceId=randomUUID(),device=newCredential(),viewer=newCredential();
  const enrollment={version:1,devices:[{deviceId,sha256:device.sha256}],viewers:[{id:'phone',sha256:viewer.sha256}]};
  const clock={now:1_800_000_000_000};const store=new RemoteStore(join(dir,'s.sqlite'));
  const relay=createRemoteRelay({enrollment,store,now:()=>clock.now});
  await new Promise(r=>relay.listen(0,'127.0.0.1',r));
  t.after(async()=>{relay.closeAllConnections();await new Promise(r=>relay.close(r));store.close();await rm(dir,{recursive:true,force:true});});
  const base='http://127.0.0.1:'+relay.address().port;
  const call=(method,path,token,data)=>fetch(base+path,{method,headers:{authorization:'Bearer '+token,...(data?{'content-type':'application/json'}:{})},body:data?JSON.stringify(data):undefined});
  const managedId=randomUUID();
  const managed={managedId,workspaceId:'ws-site',sessionKey:'a'.repeat(64),status:'idle',activity:null,lastMessage:'Done: created x.txt',startedAt:clock.now,updatedAt:clock.now};
  const beat=async(extra={})=>(await call('POST','/v1/devices/heartbeat',device.token,{protocol:1,deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}],...extra})).json();
  const on={remoteControl:true,workspaces:[{id:'ws-site',name:'site'}],managed:[managed]};
  const send=(data,token=viewer.token)=>call('POST','/v1/commands',token,{deviceId,commandId:randomUUID(),...data});
  const list=async()=>(await (await call('GET','/v1/devices',viewer.token)).json()).devices[0];
  return {clock,deviceId,device,viewer,call,beat,on,send,list,managedId};
}

test('commands need Remote control on and a known target; delivered once without the prompt kept',async t=>{
  const s=await setup(t);
  await s.beat();
  assert.equal((await s.send({type:'start',workspaceId:'ws-site',prompt:'hi'})).status,403,'off by default');
  await s.beat(s.on);
  const l=await s.list();
  assert.equal(l.remoteControl,true);assert.deepEqual(l.workspaces,[{id:'ws-site',name:'site'}]);
  assert.equal(l.managed[0].lastMessage,'Done: created x.txt');
  assert.equal((await s.send({type:'start',workspaceId:'ws-other',prompt:'hi'})).status,404);
  assert.equal((await s.send({type:'stop',managedId:'11111111-1111-4111-8111-111111111111'})).status,404);
  assert.equal((await s.send({type:'start',workspaceId:'ws-site',prompt:'hi',path:'C:/'})).status,400,'no extra fields');
  assert.equal((await s.send({type:'start',workspaceId:'ws-site',prompt:'run it'},s.device.token)).status,403,'PC cannot command itself');
  const r=await s.send({type:'start',workspaceId:'ws-site',prompt:'Create x.txt'});
  assert.equal(r.status,202);const {commandId}=await r.json();
  assert.equal((await s.call('POST','/v1/commands',s.viewer.token,{deviceId:s.deviceId,commandId,type:'stop',managedId:s.managedId})).status,409,'duplicate id');
  const took=await (await s.call('GET','/v1/devices/commands',s.device.token)).json();
  assert.equal(took.commands.length,1);
  assert.equal(took.commands[0].prompt,'Create x.txt');
  assert.equal((await s.call('GET','/v1/devices/commands',s.viewer.token)).status,403);
  // Result from the PC links the new managed session for the phone.
  const newId=randomUUID();
  await s.beat({...s.on,commandResults:[{commandId,ok:true,managedId:newId}]});
  const cmd=(await s.list()).commands.find(c=>c.commandId===commandId);
  assert.equal(cmd.state,'done');assert.equal(cmd.managedId,newId);
  const events=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events;
  assert.ok(events.some(e=>e.kind==='command_finished'&&e.ok));
  assert.ok(!JSON.stringify(events).includes('Create x.txt')&&!JSON.stringify(events).includes('created x.txt'),'no prompt or reply in activity');
});

test('long-poll returns as soon as a command is queued; unpicked commands expire',async t=>{
  const s=await setup(t);
  await s.beat(s.on);
  const started=Date.now();
  const poll=s.call('GET','/v1/devices/commands',s.device.token).then(r=>r.json());
  await new Promise(r=>setTimeout(r,200));
  await s.send({type:'stop',managedId:s.managedId});
  const got=await poll;
  assert.equal(got.commands[0].type,'stop');
  assert.ok(Date.now()-started<3000,'woken, not timed out');
  await s.send({type:'prompt',managedId:s.managedId,prompt:'again'});
  s.clock.now+=120001;
  const states=(await s.list()).commands.map(c=>c.state);
  assert.ok(states.includes('expired'));
});

test('queue is bounded and payloads are strict',async t=>{
  const s=await setup(t);
  await s.beat(s.on);
  for(let i=0;i<10;i++)assert.equal((await s.send({type:'stop',managedId:s.managedId})).status,202);
  assert.equal((await s.send({type:'stop',managedId:s.managedId})).status,429);
  for(const bad of [{type:'start',workspaceId:'ws-site',prompt:''},{type:'start',workspaceId:'ws-site',prompt:'x'.repeat(4001)},{type:'shell',command:'rm'},{type:'start',workspaceId:'../etc',prompt:'x'}])
    assert.throws(()=>parseCommandRequest({deviceId:s.deviceId,commandId:randomUUID(),...bad}));
  const base={protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  assert.throws(()=>parseHeartbeat({...base,managed:[{...s.on.managed[0],lastMessage:'x'.repeat(3001)}]}));
  assert.throws(()=>parseHeartbeat({...base,workspaces:[{id:'ws',name:'n',path:'C:/x'}]}),'paths never leave the PC');
});

test('every activity row names its PC',async t=>{
  const s=await setup(t);
  await s.beat(s.on);
  await s.send({type:'stop',managedId:s.managedId});
  await s.call('PUT','/v1/devices/away',s.viewer.token,{deviceId:s.deviceId,on:true});
  const events=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events;
  assert.ok(events.length>=2);
  for(const e of events)assert.equal(e.deviceName,'pc',e.kind);
});

test('quotas: one fresh sample per provider, Claude slots validated',async t=>{
  const s=await setup(t);
  const claude={provider:'claude-code',observedAt:s.clock.now,ordinaryUsageAllowed:null,windows:[{slot:'five_hour',usedPercent:34,windowMinutes:300,resetsAt:1795600000},{slot:'seven_day',usedPercent:12,windowMinutes:10080,resetsAt:1796000000}]};
  const codex={provider:'codex',observedAt:s.clock.now,ordinaryUsageAllowed:true,windows:[{slot:'primary',usedPercent:5,windowMinutes:300,resetsAt:null}]};
  await s.beat({quota:codex,quotas:[claude,codex]});
  const l=await s.list();
  assert.deepEqual(l.quotas.map(q=>q.provider).sort(),['claude-code','codex']);
  assert.equal(l.quota.provider,'codex','legacy field kept');
  s.clock.now+=15*60000;await s.beat({quotas:[claude,codex]});
  assert.equal((await s.list()).quotas.length,2,'kept with their age for a while');
  s.clock.now+=6*3600000;await s.beat({quotas:[claude,codex]});
  assert.deepEqual((await s.list()).quotas,[],'stale samples are dropped, never shown as zero');
  const base={protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  assert.throws(()=>parseHeartbeat({...base,quotas:[{...claude,windows:[{...claude.windows[0],slot:'hourly'}]}]}));
  assert.throws(()=>parseHeartbeat({...base,quotas:[claude,claude]}));
});

test('task queue: commands target the PC folders and tasks; transitions notify without the prompt',async t=>{
  const s=await setup(t);
  const task=(state,preview='Create x')=>({taskId:'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',position:0,state,preview,createdAt:s.clock.now,updatedAt:s.clock.now});
  const q=(tasks,paused=false,reason=null)=>({workspaceId:'ws-site',paused,reason,resumeAt:null,tasks});
  await s.beat({...s.on,queues:[q([task('queued')])]});
  assert.equal((await s.list()).queues[0].tasks[0].preview,'Create x');
  assert.equal((await s.send({type:'enqueue',workspaceId:'ws-site',prompt:'Run tests'})).status,202);
  assert.equal((await s.send({type:'enqueue',workspaceId:'ws-other',prompt:'x'})).status,404);
  assert.equal((await s.send({type:'move',taskId:'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',position:0})).status,202);
  assert.equal((await s.send({type:'cancel',taskId:'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'})).status,404);
  assert.equal((await s.send({type:'resume',workspaceId:'ws-site'})).status,202);
  assert.equal((await s.send({type:'move',taskId:'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',position:99})).status,400);
  await s.beat({...s.on,queues:[q([task('running')])]});
  await s.beat({...s.on,queues:[q([task('failed')],true,'failed')]});
  await s.beat({...s.on,queues:[q([task('queued')])]});
  await s.beat({...s.on,queues:[q([task('done')])]});
  const events=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events;
  const kinds=events.map(e=>e.kind);
  assert.ok(kinds.includes('task_finished')&&kinds.includes('queue_done'),kinds.join());
  assert.ok(!JSON.stringify(events).includes('Create x'),'no prompt text in activity');
});

test('projects: git summary without paths; diffs only for listed files, only for the asking phone, 10 minutes',async t=>{
  const s=await setup(t);
  const project={projectId:'0123456789abcdef',name:'site',branch:'main',ahead:1,behind:0,files:[{path:'src/app.ts',status:'M',added:3,deleted:1},{path:'new.txt',status:'?',added:null,deleted:null}],moreFiles:0,
    lastCheck:{kind:'test',tool:'npm',passed:5,failed:0,ok:true,at:s.clock.now},updatedAt:s.clock.now};
  await s.beat({projects:[project]});
  assert.equal((await s.list()).projects[0].files[0].path,'src/app.ts');
  // Diff does not need Remote control, but the file must be listed.
  assert.equal((await s.send({type:'diff',projectId:'0123456789abcdef',file:'.env'})).status,404);
  assert.equal((await s.send({type:'diff',projectId:'0123456789abcdef',file:'../x'})).status,400);
  const r=await s.send({type:'diff',projectId:'0123456789abcdef',file:'src/app.ts'});
  assert.equal(r.status,202);const {commandId}=await r.json();
  assert.equal((await s.call('GET','/v1/diffs/'+commandId,s.viewer.token)).status,404,'not ready');
  // Upload before delivery is refused; after the PC took the command it is accepted.
  const up=(data)=>s.call('POST','/v1/devices/diffs',s.device.token,{commandId,file:'src/app.ts',text:'@@\n+x\n',truncated:false,...data});
  assert.equal((await up()).status,404);
  const took=await (await s.call('GET','/v1/devices/commands',s.device.token)).json();
  assert.deepEqual(took.commands.map(c=>[c.type,c.projectId,c.file]),[['diff','0123456789abcdef','src/app.ts']]);
  assert.equal((await up({text:'x'.repeat(24*1024+1)})).status,400,'bounded');
  assert.equal((await up()).status,200);
  const got=await s.call('GET','/v1/diffs/'+commandId,s.viewer.token);
  assert.equal(got.status,200);assert.equal((await got.json()).text,'@@\n+x\n');
  assert.equal((await s.call('GET','/v1/diffs/'+commandId,s.device.token)).status,403);
  s.clock.now+=600001;
  assert.equal((await s.call('GET','/v1/diffs/'+commandId,s.viewer.token)).status,410);
  // A failing check is recorded without output.
  s.clock.now+=1000;
  await s.beat({projects:[{...project,lastCheck:{kind:'test',tool:'npm',passed:4,failed:1,ok:false,at:s.clock.now},updatedAt:s.clock.now}]});
  const ev=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events.find(e=>e.kind==='check_finished');
  assert.equal(ev.ok,false);assert.equal(ev.tool,'npm');
  const base={protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  assert.throws(()=>parseHeartbeat({...base,projects:[{...project,name:'C:/Users/me/site'}]}),'no paths as names');
});

test('conversations: last reply on sessions; chat only for the asking phone; continue needs canContinue',async t=>{
  const s=await setup(t);
  const key='c'.repeat(64);
  const session=(over={})=>({sessionKey:key,seq:1,status:'idle',lastKnownStatus:'idle',freshness:'observed',lastObservedAt:s.clock.now,source:'official_hook',pendingCount:0,provider:'claude-code',host:'terminal',lastReply:'Fixed the login bug.',...over});
  await s.beat({sessions:[session()]});
  assert.equal((await s.list()).sessions[0].lastReply,'Fixed the login bug.');
  // Transcript works without Remote control; continue does not.
  assert.equal((await s.send({type:'transcript',sessionKey:'d'.repeat(64)})).status,404);
  assert.equal((await s.send({type:'continue',sessionKey:key,prompt:'go on'})).status,403);
  const r=await s.send({type:'transcript',sessionKey:key});
  assert.equal(r.status,202);const {commandId}=await r.json();
  const up=(data)=>s.call('POST','/v1/devices/transcripts',s.device.token,{commandId,messages:[{role:'user',text:'Fix it',at:s.clock.now},{role:'tool',text:'Used Edit',at:null},{role:'assistant',text:'Done.',at:s.clock.now}],truncated:false,...data});
  assert.equal((await up()).status,404,'not delivered yet');
  await s.call('GET','/v1/devices/commands',s.device.token);
  assert.equal((await up({messages:[{role:'system',text:'x',at:null}]})).status,400);
  assert.equal((await up()).status,200);
  const got=await s.call('GET','/v1/transcripts/'+commandId,s.viewer.token);
  assert.equal(got.status,200);assert.equal((await got.json()).messages[2].text,'Done.');
  assert.equal((await s.call('GET','/v1/transcripts/'+commandId,s.device.token)).status,403);
  s.clock.now+=600001;
  assert.equal((await s.call('GET','/v1/transcripts/'+commandId,s.viewer.token)).status,410);
  // Continue: only when the PC says so; activity keeps no prompt.
  await s.beat({...s.on,sessions:[session({canContinue:true})]});
  assert.equal((await s.send({type:'continue',sessionKey:key,prompt:'secret next step'})).status,202);
  const events=(await (await s.call('GET','/v1/activity',s.viewer.token)).json()).events;
  assert.ok(events.some(e=>e.kind==='session_continued'));
  assert.ok(!JSON.stringify(events).includes('secret next step'));
  const base={protocol:1,deviceId:s.deviceId,name:'pc',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  assert.throws(()=>parseHeartbeat({...base,sessions:[session({lastReply:'x'.repeat(301)})]}));
  assert.throws(()=>parseHeartbeat({...base,sessions:[session({lastReply:'a\nb'})]}));
});

test('a run can name its agent: Codex as well as Claude Code',async()=>{
  const {parseManaged,parseCommandRequest}=await import('../packages/protocol/src/index.mjs');
  const m={managedId:'11111111-1111-4111-8111-111111111111',workspaceId:'ws-1',sessionKey:null,status:'idle',activity:null,lastMessage:'',startedAt:1,updatedAt:1};
  assert.deepEqual(parseManaged([m])[0],m,'older agents send no agent field');
  assert.equal(parseManaged([{...m,agent:'codex'}])[0].agent,'codex');
  assert.throws(()=>parseManaged([{...m,agent:'rm-rf'}]));
  const start={deviceId:'22222222-2222-4222-8222-222222222222',commandId:'33333333-3333-4333-8333-333333333333',type:'start',workspaceId:'ws-1',prompt:'hi'};
  assert.equal(parseCommandRequest({...start,agent:'codex'}).agent,'codex');
  assert.throws(()=>parseCommandRequest({...start,agent:'other'}));
});
