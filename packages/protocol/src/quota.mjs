// A reading is shown for up to 6 h with its age: some agents (Kiro) refresh their own figure rarely.
const TTL=6*60*60*1000;
// Agents whose usage the PC agent can read, and the windows a reading may carry:
// Codex primary/secondary; Claude five_hour/seven_day; Cursor and Kiro monthly; others daily/weekly/credits.
export const QUOTA_PROVIDERS=Object.freeze(['claude-code','codex','cursor','kiro','gemini-cli','qoder','qwen-code','grok','kimi','droid','kilo-code','opencode']);
const SLOTS=Object.freeze(['primary','secondary','five_hour','seven_day','daily','weekly','monthly','credits']);
function exact(v,keys){return !!v&&typeof v==='object'&&!Array.isArray(v)&&Object.keys(v).length===keys.length&&keys.every(k=>Object.hasOwn(v,k));}
const integer=(v,min,max)=>Number.isSafeInteger(v)&&v>=min&&v<=max;
export function parseQuota(v){
  if(!exact(v,['provider','observedAt','ordinaryUsageAllowed','windows'])||!QUOTA_PROVIDERS.includes(v.provider)||!integer(v.observedAt,0,Number.MAX_SAFE_INTEGER)||
    (v.ordinaryUsageAllowed!==null&&typeof v.ordinaryUsageAllowed!=='boolean')||!Array.isArray(v.windows)||v.windows.length<1||v.windows.length>4)throw Error('invalid_quota');
  const slots=new Set();
  const windows=v.windows.map(w=>{
    if(!exact(w,['slot','usedPercent','windowMinutes','resetsAt'])||!SLOTS.includes(w.slot)||slots.has(w.slot)||
      !integer(w.usedPercent,0,1000)||(w.windowMinutes!==null&&!integer(w.windowMinutes,1,525600))||(w.resetsAt!==null&&!integer(w.resetsAt,0,4102444800)))throw Error('invalid_quota_window');
    slots.add(w.slot);return {slot:w.slot,usedPercent:w.usedPercent,windowMinutes:w.windowMinutes,resetsAt:w.resetsAt};
  });
  return {provider:v.provider,observedAt:v.observedAt,ordinaryUsageAllowed:v.ordinaryUsageAllowed,windows};
}
/** One sample per provider. */
export function parseQuotas(v){
  if(!Array.isArray(v)||v.length>QUOTA_PROVIDERS.length)throw Error('invalid_quota');
  const seen=new Set();
  return v.map(q=>{const p=parseQuota(q);if(seen.has(p.provider))throw Error('invalid_quota');seen.add(p.provider);return p;});
}
// Monthly or credit-only readings (Kiro, Cursor) stay up to 7 days, shown with their age.
const LONG_TTL=7*24*60*60*1000;
const ttl=q=>q.windows.length&&q.windows.every(w=>w.slot==='monthly'||w.slot==='credits')?LONG_TTL:TTL;
export function freshQuota(quota,{now,deviceOnline}){
  return quota&&deviceOnline&&quota.observedAt<=now+30000&&now-quota.observedAt<ttl(quota)?quota:undefined;
}
