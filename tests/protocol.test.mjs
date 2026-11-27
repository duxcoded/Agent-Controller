import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { parseHeartbeat } from '../packages/protocol/src/index.mjs';
const fixture=()=>({protocol:1,deviceId:randomUUID(),name:'DEV-PC',platform:'win32',providers:[{id:'claude-code',detected:true},{id:'codex',detected:false}]});
test('valid heartbeat normalizes',()=>{const x=fixture();assert.deepEqual(parseHeartbeat(x),x)});
test('reject malformed, duplicate, unknown and extra fields',()=>{
  for(const x of [null,{...fixture(),protocol:2},{...fixture(),secret:'bad'},{...fixture(),deviceId:'x'},{...fixture(),providers:[{id:'codex',detected:true},{id:'codex',detected:false}]},{...fixture(),providers:[{id:'codex',detected:1},{id:'claude-code',detected:false}]}]) assert.throws(()=>parseHeartbeat(x));
});
