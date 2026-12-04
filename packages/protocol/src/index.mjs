import {parseQuota,parseQuotas} from './quota.mjs';
import { parseInventory } from './integrations.mjs';
export const PROTOCOL_VERSION = 1;
export const PROVIDERS = Object.freeze(['claude-code','codex']);
export { SESSION_STATES } from './session-snapshot.mjs';
import { parseSessionSnapshot } from './session-snapshot.mjs';
import { parseApprovals, parseAway } from './approval.mjs';
import { parseWorkspaces, parseManaged, parseCommandResults, parseQueues, parseProjects } from './control.mjs';
export * from './control.mjs';
export * from './approval.mjs';

function fail() { throw new Error('invalid_heartbeat'); }
function object(v) { return v !== null && typeof v === 'object' && !Array.isArray(v); }
function exact(v, keys) { return object(v) && Object.keys(v).length === keys.length && keys.every(k=>Object.hasOwn(v,k)); }
const B64URL = /^[A-Za-z0-9_-]+$/;
/** docs/51 step 4: the sealed, signed part of a heartbeat. Only its shape is checked here; the
 * phone verifies the PC's signature and opens the box. */
export const MAX_BOX = 192 * 1024;
export function parseEnvelope(v) {
  if (!exact(v, ['epoch', 'seq', 'keys', 'box', 'sig'])) fail();
  if (!Number.isSafeInteger(v.epoch) || v.epoch < 1 || !Number.isSafeInteger(v.seq) || v.seq < 1 || v.seq > 2 ** 20) fail();
  if (!Array.isArray(v.keys) || v.keys.length > 10) fail();
  const ids = new Set();
  const keys = v.keys.map(k => {
    if (!exact(k, ['id', 'ct']) || typeof k.id !== 'string' || !/^[0-9a-f]{16}$/.test(k.id) || ids.has(k.id)) fail();
    if (typeof k.ct !== 'string' || k.ct.length < 40 || k.ct.length > 200 || !B64URL.test(k.ct)) fail();
    ids.add(k.id); return { id: k.id, ct: k.ct };
  });
  if (typeof v.box !== 'string' || v.box.length < 40 || v.box.length > MAX_BOX || !B64URL.test(v.box)) fail();
  if (typeof v.sig !== 'string' || v.sig.length !== 86 || !B64URL.test(v.sig)) fail();
  return { epoch: v.epoch, seq: v.seq, keys, box: v.box, sig: v.sig };
}
/** docs/51 step 5: the relay logins of the phones this PC trusts. With it, only these phones see
 * the PC, its activity and its push, and only they may send it commands. */
export function parseViewers(v) {
  if (!Array.isArray(v) || v.length > 32 || new Set(v).size !== v.length || !v.every(x => typeof x === 'string' && /^[A-Za-z0-9_.:-]{1,80}$/.test(x))) fail();
  return [...v];
}
export function parseHeartbeat(v) {
  if (!object(v) || !exact(v,['protocol','deviceId','name','platform','providers',...(Object.hasOwn(v,'inventory')?['inventory']:[]),...(Object.hasOwn(v,'sessions')?['sessions']:[]),...(Object.hasOwn(v,'collectorEnabled')?['collectorEnabled']:[]),...(Object.hasOwn(v,'quota')?['quota']:[]),...(Object.hasOwn(v,'approvals')?['approvals']:[]),...(Object.hasOwn(v,'away')?['away']:[]),...['remoteControl','remoteDesktop','workspaces','managed','commandResults','quotas','queues','projects','signed','trustedPhones','e2ee','viewers'].filter(k=>Object.hasOwn(v,k))]) || v.protocol !== PROTOCOL_VERSION) fail();
  if(Object.hasOwn(v,'collectorEnabled')&&typeof v.collectorEnabled!=='boolean')fail();
  if (typeof v.deviceId !== 'string' || !/^[a-f0-9-]{36}$/i.test(v.deviceId)) fail();
  if (typeof v.name !== 'string' || v.name.length < 1 || v.name.length > 100 || /[\x00-\x1f\x7f]/.test(v.name)) fail();
  if (!['win32','darwin','linux'].includes(v.platform)) fail();
  if (!Array.isArray(v.providers) || v.providers.length !== PROVIDERS.length) fail();
  const seen = new Set();
  const providers = v.providers.map(p=>{
    if (!exact(p,['id','detected']) || !PROVIDERS.includes(p.id) || seen.has(p.id) || typeof p.detected !== 'boolean') fail();
    seen.add(p.id);
    return {id:p.id,detected:p.detected};
  });
  return {protocol:PROTOCOL_VERSION,deviceId:v.deviceId,name:v.name,platform:v.platform,providers,...(Object.hasOwn(v,'inventory')?{inventory:parseInventory(v.inventory)}:{}),...(Object.hasOwn(v,'sessions')?{sessions:parseSessionSnapshot(v.sessions)}:{}),...(Object.hasOwn(v,'collectorEnabled')?{collectorEnabled:v.collectorEnabled}:{}),...(Object.hasOwn(v,'quota')?{quota:parseQuota(v.quota)}:{}),...(Object.hasOwn(v,'approvals')?{approvals:parseApprovals(v.approvals)}:{}),...(Object.hasOwn(v,'away')?{away:parseAway(v.away)}:{}),...(Object.hasOwn(v,'remoteControl')?{remoteControl:v.remoteControl===true?true:v.remoteControl===false?false:fail()}:{}),...(Object.hasOwn(v,'remoteDesktop')?{remoteDesktop:v.remoteDesktop===true?true:v.remoteDesktop===false?false:fail()}:{}),...(Object.hasOwn(v,'workspaces')?{workspaces:parseWorkspaces(v.workspaces)}:{}),...(Object.hasOwn(v,'managed')?{managed:parseManaged(v.managed)}:{}),...(Object.hasOwn(v,'commandResults')?{commandResults:parseCommandResults(v.commandResults)}:{}),...(Object.hasOwn(v,'quotas')?{quotas:parseQuotas(v.quotas)}:{}),...(Object.hasOwn(v,'queues')?{queues:parseQueues(v.queues)}:{}),...(Object.hasOwn(v,'projects')?{projects:parseProjects(v.projects)}:{}),...(Object.hasOwn(v,'signed')?{signed:v.signed===true?true:fail()}:{}),...(Object.hasOwn(v,'e2ee')?{e2ee:parseEnvelope(v.e2ee)}:{}),...(Object.hasOwn(v,'viewers')?{viewers:parseViewers(v.viewers)}:{}),...(Object.hasOwn(v,'trustedPhones')?{trustedPhones:Array.isArray(v.trustedPhones)&&v.trustedPhones.length<=10&&v.trustedPhones.every(x=>typeof x==='string'&&/^[0-9a-f]{16}$/.test(x))?[...v.trustedPhones]:fail()}:{})};
}
