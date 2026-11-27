import {INTEGRATION_IDS,HOST_IDS} from './integrations.mjs';
// Metadata only. No prompt, full path, native identifier or permission payload. Optional display
// metadata: `project` (folder name only) and `activity` (latest tool name only).
export const MAX_SNAPSHOT_SESSIONS=24;
export const OBSERVATION_TTL_MS=120000;
// Same windows as the native agent store: stable observed states stay valid for 12 h while the device
// is online; activity states need an event at least every 10 min. Nothing is inferred as completed.
export const STABLE_WINDOW_MS=12*3600000;
export const ACTIVE_WINDOW_MS=10*60000;
const STABLE=new Set(['idle','waiting_approval','waiting_input','failed','interrupted','rate_limited','completed']);
export const freshnessWindow=status=>STABLE.has(status)?STABLE_WINDOW_MS:ACTIVE_WINDOW_MS;
// Folder name: no path separators or control characters. Tool name: identifier characters only.
export const validProject=v=>typeof v==='string'&&v.trim().length>0&&v.length<=64&&![...v].some(c=>c.charCodeAt(0)<32||c.charCodeAt(0)===127||c==='/'||c===String.fromCharCode(92));
export const validActivity=v=>typeof v==='string'&&/^[A-Za-z0-9_.:-]{1,64}$/.test(v);
export const SESSION_STATES=Object.freeze(['discovered','starting','running','waiting_input','waiting_approval','idle','rate_limited','failed','completed','interrupted','unknown']);
const sources=new Set(['official_api','official_hook','documented_log']);
const keys=['sessionKey','seq','status','lastKnownStatus','freshness','lastObservedAt','source','pendingCount'];
/** Start of Claude's last reply: one line, ≤300 UTF-16 units, no control characters. */
export function validReply(s){
  if(typeof s!=='string'||s.length<1||s.length>300)return false;
  for(let i=0;i<s.length;i++){const c=s.charCodeAt(i);if(c<32||c===127)return false;}
  return true;
}
export function parseSessionSnapshot(value){
  if(!Array.isArray(value)||value.length>MAX_SNAPSHOT_SESSIONS)throw new Error('invalid_session_snapshot');
  const seen=new Set();
  return value.map(v=>{
    const hasIdentity=v&&typeof v==='object'&&(Object.hasOwn(v,'provider')||Object.hasOwn(v,'host'));
    const optional=v&&typeof v==='object'?['project','activity','lastReply','canContinue'].filter(k=>Object.hasOwn(v,k)):[];
    const allowed=[...keys,...(hasIdentity?['provider','host']:[]),...optional];
    if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==allowed.length||allowed.some(k=>!Object.hasOwn(v,k))||
       (hasIdentity&&(!INTEGRATION_IDS.includes(v.provider)||!HOST_IDS.includes(v.host)))||
       typeof v.sessionKey!=='string'||!/^[a-f0-9]{64}$/.test(v.sessionKey)||seen.has(v.sessionKey)||
       !Number.isSafeInteger(v.seq)||v.seq<1||
       !SESSION_STATES.includes(v.status)||!SESSION_STATES.includes(v.lastKnownStatus)||
       !['observed','stale'].includes(v.freshness)||!sources.has(v.source)||
       !Number.isSafeInteger(v.lastObservedAt)||v.lastObservedAt<0||
       !Number.isInteger(v.pendingCount)||v.pendingCount<0||v.pendingCount>64||
       (Object.hasOwn(v,'project')&&!validProject(v.project))||(Object.hasOwn(v,'activity')&&!validActivity(v.activity))||
       (Object.hasOwn(v,'lastReply')&&!validReply(v.lastReply))||(Object.hasOwn(v,'canContinue')&&typeof v.canContinue!=='boolean')||
       (v.freshness==='stale'&&v.status!=='unknown')||
       (v.freshness==='observed'&&v.status!==v.lastKnownStatus))throw new Error('invalid_session_snapshot');
    seen.add(v.sessionKey);
    return Object.fromEntries(allowed.map(k=>[k,v[k]]));
  });
}
export function toSessionSnapshot(views){
  // Prioritize fresh explicit requests, then fresh active observations,
  // followed by the existing newest-first local order.
  const rank=v=>v.freshness!=='observed'?2:['waiting_approval','waiting_input','running'].includes(v.status)?0:1;
  return parseSessionSnapshot([...views].sort((a,b)=>rank(a)-rank(b)||b.lastObservedAt-a.lastObservedAt).slice(0,MAX_SNAPSHOT_SESSIONS).map(v=>({
    sessionKey:v.sessionKey,seq:v.seq,status:v.status,lastKnownStatus:v.lastKnownStatus,
    freshness:v.freshness,lastObservedAt:v.lastObservedAt,source:v.source,pendingCount:v.pending.length,...(v.provider&&v.host?{provider:v.provider,host:v.host}:{}),
  })));
}
// Stale sessions stay visible for 1 h after their last event, then are left out.
export const STALE_VISIBLE_MS=3600000;
export function ageSessionSnapshot(rows,{now,deviceOnline}){
  return rows.filter(v=>v.freshness==='observed'&&deviceOnline&&now-v.lastObservedAt<freshnessWindow(v.lastKnownStatus)||now-v.lastObservedAt<STALE_VISIBLE_MS).map(v=>{
    const age=now-v.lastObservedAt;
    if(!deviceOnline||age>=freshnessWindow(v.lastKnownStatus)||age < -30000||v.freshness==='stale'){
      // A stale session cannot be continued from the phone.
      const {canContinue,...rest}=v;
      return {...rest,status:'unknown',freshness:'stale'};
    }
    return {...v};
  });
}
