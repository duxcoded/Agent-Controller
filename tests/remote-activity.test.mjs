import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {RemoteStore} from '../apps/server/src/remote/store.mjs';
test('activity records observed transitions, not stale guesses or repeat heartbeat',()=>{
  const store=new RemoteStore(':memory:'),id=randomUUID(),allowed=new Set([id]);
  const h={protocol:1,deviceId:id,name:'fixture',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]};
  const session=(status,at,freshness='observed')=>({sessionKey:'a'.repeat(64),seq:1,status,lastKnownStatus:freshness==='stale'?'running':status,freshness,lastObservedAt:at,source:'official_hook',pendingCount:0,provider:'cursor',host:'cursor'});
  try{
    store.save({...h,sessions:[session('running',1000)]},1000);
    assert.equal(store.activity(allowed,1000).length,2);
    store.save({...h,sessions:[session('running',1000)]},2000);
    assert.equal(store.activity(allowed,2000).length,2);
    store.save({...h,sessions:[session('idle',3000)]},3000);
    assert.equal(store.activity(allowed,3000)[0].status,'idle');
    store.save({...h,sessions:[session('unknown',3000,'stale')]},4000);
    assert.equal(store.activity(allowed,4000).length,3);
    assert.equal(store.activity(new Set(),4000).length,0);
    assert.equal(store.activity(allowed,8*86400000).length,0);
  }finally{store.close();}
});
