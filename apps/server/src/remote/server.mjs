import {createServer} from 'node:http';
// Push notifications are a Cloud feature: the open-source relay ships without push.mjs.
const pushModule=await import('./push.mjs').catch(()=>null);
import {Pairing} from './pairing.mjs';
import {DevicePairing,DEVICE_UUID} from './device-pairing.mjs';
import {authenticate,parseEnrollment} from './auth.mjs';
import {parseHeartbeat,parseDecision,parseAwayRequest,parseCommandRequest,parseDiffUpload,parseTranscriptUpload,MAX_DIFF} from '../../../../packages/protocol/src/index.mjs';
const MAX=65536;
const MAX_HEARTBEAT=262144;
const reply=(res,status,value)=>{res.writeHead(status,{'content-type':'application/json; charset=utf-8','cache-control':'no-store','x-content-type-options':'nosniff','referrer-policy':'no-referrer'});res.end(JSON.stringify(value));};
async function body(req,max=MAX){
  let n=0;const chunks=[];
  for await(const chunk of req){n+=chunk.length;if(n>max)throw Error('body_too_large');chunks.push(chunk);}
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}
/**
 * `limitsFor(tenant)` (optional) returns {maxViewers} for phone codes a PC of that tenant asks for.
 * Tenants are null on a self-hosted relay, so every phone sees every PC as before.
 */
export function createRemoteRelay({enrollment,store,now=Date.now,pushEnabled=false,sendPush=null,limitsFor=null}){
  const entries=parseEnrollment(enrollment);
  const pairing=new Pairing(store.db,{staticViewerCount:entries.filter(e=>e.role==='viewer').length});
  const devices=new DevicePairing(store.db,{staticDeviceIds:entries.filter(e=>e.role==='device').map(e=>e.id)});
  const push=pushModule?new pushModule.PushRegistry(store.db):null;
  if(!push)pushEnabled=false;
  const rates=new Map(),claims=new Map();let claimWindow=-1,claimTotal=0;
  // Claims are unauthenticated: a budget per client (the TLS proxy's X-Real-IP, else the address it
  // appended last to X-Forwarded-For) and a larger one for the whole relay, so one client cannot
  // block pairing for everyone else.
  const CLAIMS_PER_CLIENT=60,CLAIMS_TOTAL=600;
  const clientOf=req=>{
    const real=req.headers['x-real-ip'];
    if(typeof real==='string'&&real.length<=64)return real.trim();
    const fwd=req.headers['x-forwarded-for'];
    if(typeof fwd==='string'&&fwd.length<=512)return fwd.split(',').pop().trim();
    return 'direct';
  };
  const viewerCodes=new Map();
  // Per authenticated credential; proxy must additionally limit unauthenticated traffic.
  function limit(auth,at){
    const key=auth.role+':'+auth.id,minute=Math.floor(at/60000);
    for(const [id,r] of rates)if(r.minute!==minute)rates.delete(id);
    const r=rates.get(key);const next=r?.minute===minute?r.count+1:1;
    rates.set(key,{minute,count:next});return next<=120;
  }
  store.prune(devices.allowed(),now());
  // Long-poll waiters for remote-control commands, woken when a phone queues one.
  const waiters=new Map();
  const wake=id=>{for(const fn of waiters.get(id)??[])fn();waiters.delete(id);};
  const LONG_POLL_MS=12000;
  const server=createServer({requestTimeout:20000,headersTimeout:5000,maxHeaderSize:8192,keepAliveTimeout:5000},async(req,res)=>{
    try{
      // Direct requests only from local reverse proxy. No CORS/browser support.
      if(req.socket.remoteAddress!=='127.0.0.1'&&req.socket.remoteAddress!=='::ffff:127.0.0.1')return reply(res,403,{error:'proxy_only'});
      if(req.headers.origin||req.headers['sec-fetch-site'])return reply(res,403,{error:'browser_not_supported'});
      const path=req.url;
      if(req.method==='GET'&&path==='/health')return reply(res,200,{status:'ok',protocol:1,mode:'self-hosted'});
      if(req.method==='POST'&&(path==='/v1/pairing/claim'||path==='/v1/devices/claim')){
        // One global budget shared by viewer and device claims.
        const at=now(),minute=Math.floor(at/60000);
        if(minute!==claimWindow){claimWindow=minute;claimTotal=0;claims.clear();}
        const client=clientOf(req),mine=(claims.get(client)??0)+1;
        if(mine>CLAIMS_PER_CLIENT||++claimTotal>CLAIMS_TOTAL)return reply(res,429,{error:'rate_limit'});
        if(claims.size<10000)claims.set(client,mine);
      }
      if(req.method==='POST'&&path==='/v1/devices/claim'){
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        const v=await body(req);
        if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==2||typeof v.code!=='string'||typeof v.deviceId!=='string'||!DEVICE_UUID.test(v.deviceId))return reply(res,400,{error:'invalid_claim'});
        const grant=devices.claim(v.code,v.deviceId,now());
        if(grant?.error==='device_exists')return reply(res,409,{error:'device_exists'});
        return grant?reply(res,200,grant):reply(res,401,{error:'invalid_or_expired_code'});
      }
      if(req.method==='POST'&&path==='/v1/pairing/claim'){
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        const v=await body(req);
        if(!v||typeof v!=='object'||Object.keys(v).length!==1||typeof v.code!=='string')return reply(res,400,{error:'invalid_claim'});
        const grant=pairing.claim(v.code,now());
        return grant?reply(res,200,grant):reply(res,401,{error:'invalid_or_expired_code'});
      }
      const paired=pairing.authenticate(req.headers.authorization);
      const auth=authenticate(entries,req.headers.authorization)??paired??devices.authenticate(req.headers.authorization);
      if(!auth)return reply(res,401,{error:'unauthorized'});
      // A phone sees and commands only PCs of its own tenant (static enrollment: the null tenant).
      const tenant=auth.tenant??null;
      const at=now();if(!limit(auth,at))return reply(res,429,{error:'rate_limit'});
      if(req.method==='POST'&&path==='/v1/devices/heartbeat'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        if(Number(req.headers['content-length'])>MAX)return reply(res,413,{error:'body_too_large'});
        // A sealed heartbeat (docs/51 step 4) carries the skeleton plus the whole heartbeat encrypted.
        const h=parseHeartbeat(await body(req,MAX_HEARTBEAT));
        if(h.deviceId!==auth.id)return reply(res,403,{error:'device_mismatch'});
        store.save(h,now());
        // Relay -> PC channel: answers for approvals this PC still waits on, and the away switch.
        return reply(res,200,{accepted:true,protocol:1,decisions:store.decisionsFor(h),away:store.away(h.deviceId)});
      }
      if(req.method==='GET'&&path==='/v1/devices'){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        return reply(res,200,{devices:store.list(devices.allowed(tenant),at,auth.id),mode:'self-hosted'});
      }
      if(path==='/v1/push'){
        // Only dynamic paired viewers may opt in. Never expose registration token.
        if(auth.role!=='viewer'||!paired||paired.id!==auth.id)return reply(res,403,{error:'paired_viewer_required'});
        if(!push)return req.method==='GET'?reply(res,200,{enabled:false,registered:false}):req.method==='DELETE'?reply(res,200,{registered:false}):reply(res,503,{error:'push_disabled'});
        if(req.method==='GET')return reply(res,200,{enabled:pushEnabled,...push.status(auth.id,at)});
        if(req.method==='DELETE'){push.remove(auth.id);return reply(res,200,{registered:false});}
        if(req.method==='PUT'){
          if(!pushEnabled)return reply(res,503,{error:'push_disabled'});
          if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
          const v=await body(req);
          if(!v||typeof v!=='object'||Object.keys(v).length!==1||typeof v.token!=='string')return reply(res,400,{error:'invalid_registration'});
          return reply(res,200,{enabled:true,...push.register(auth.id,v.token,now())});
        }
      }
      if((req.method==='POST'&&path==='/v1/approvals/decide')||(req.method==='PUT'&&path==='/v1/devices/away')){
        // Controls are for viewers only, on a PC this relay currently allows.
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        const raw=await body(req);
        if(path==='/v1/devices/away'){
          let v;try{v=parseAwayRequest(raw);}catch{return reply(res,400,{error:'invalid_request'});}
          if(!devices.allowed(tenant).has(v.deviceId))return reply(res,404,{error:'device_unavailable'});
          if(store.requiresSigned(v.deviceId))return reply(res,409,{error:'e2ee_required'});
          return reply(res,200,{away:store.changeAway(v.deviceId,v.on,now(),auth.id)});
        }
        let v;try{v=parseDecision(raw);}catch{return reply(res,400,{error:'invalid_request'});}
        if(!devices.allowed(tenant).has(v.deviceId))return reply(res,404,{error:'approval_unavailable'});
        if(store.requiresSigned(v.deviceId))return reply(res,409,{error:'e2ee_required'});
        const result=store.decide(v,auth.id,now());
        if(result==='already_decided')return reply(res,409,{error:'already_decided'});
        if(result==='invalid_answers')return reply(res,400,{error:'invalid_answers'});
        if(result!=='ok')return reply(res,404,{error:'approval_unavailable'});
        return reply(res,200,{ok:true});
      }
      // One-QR phone onboarding (docs/51 §3): a connected PC asks for a one-time phone code to put
      // in its "Add a phone" QR next to the face-to-face offer. At most 3 per PC per 5 minutes.
      if(req.method==='POST'&&path==='/v1/devices/viewer-code'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        const at=now(),recent=(viewerCodes.get(auth.id)??[]).filter(t=>t>at-5*60000);
        if(recent.length>=3)return reply(res,429,{error:'rate_limit'});
        let grant;try{grant=pairing.issue(at,auth.id,{tenant,...(limitsFor?.(tenant)??{})});}catch{return reply(res,409,{error:'viewer_limit'});}
        viewerCodes.set(auth.id,[...recent,at]);
        return reply(res,200,{code:grant.code,expiresAt:grant.expiresAt});
      }
      // Disconnect on the PC: it deletes its own login, so the same PC can connect again with a new
      // code. Phones it added are signed out unless another PC still uses them.
      if(req.method==='DELETE'&&path==='/v1/devices/self'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        if(devices.staticIds.has(auth.id))return reply(res,409,{error:'static_device'});
        const leaving=devices.phonesLeavingWith(auth.id);
        const tokens=leaving.map(id=>push?.token(id,now())).filter(Boolean);
        if(!devices.revoke(auth.id))return reply(res,401,{error:'unauthorized'});
        wake(auth.id);
        if(tokens.length&&sendPush)await Promise.race([Promise.all(tokens.map(t=>sendPush(t,'signed_out').catch(()=>{}))),new Promise(r=>setTimeout(r,3000))]);
        return reply(res,200,{revoked:true});
      }
      // Removing a phone on the PC signs it out here too, if this PC created its login and no other
      // PC still uses it (that PC keeps working with the phone).
      const signout=/^\/v1\/devices\/viewers\/(paired-[0-9a-f-]{36})$/.exec(path);
      if(req.method==='DELETE'&&signout){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        const row=store.db.prepare('SELECT issued_by FROM paired_viewers WHERE id=?').get(signout[1]);
        if(!row||row.issued_by!==auth.id)return reply(res,404,{error:'unknown_viewer'});
        if(devices.phoneUsedElsewhere(signout[1],auth.id))return reply(res,200,{revoked:false,usedByAnotherPc:true});
        // Tell the phone first (its push registration goes with the login), at most 3 s.
        const token=push?.token(signout[1],now());
        if(token&&sendPush)await Promise.race([sendPush(token,'signed_out').catch(()=>{}),new Promise(r=>setTimeout(r,3000))]);
        return pairing.revokeIssuedBy(signout[1],auth.id)?reply(res,200,{revoked:true,notified:!!(token&&sendPush)}):reply(res,404,{error:'unknown_viewer'});
      }
      // End-to-end pairing mailbox (docs/51 §3): the relay only stores opaque requests.
      const pair=/^\/v1\/pair\/([0-9a-f-]{36})$/.exec(path);
      if(req.method==='POST'&&pair){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        let v;try{v=await body(req);}catch{return reply(res,400,{error:'invalid_request'});}
        if(!v||typeof v!=='object'||Object.keys(v).length!==1||typeof v.request!=='string'||!/^[A-Za-z0-9_-]{16,2048}$/.test(v.request))return reply(res,400,{error:'invalid_request'});
        if(!devices.allowed(tenant).has(pair[1]))return reply(res,404,{error:'unknown_target'});
        return store.addPairRequest(pair[1],auth.id,v.request,now())?reply(res,202,{queued:true}):reply(res,429,{error:'pairing_busy'});
      }
      if(req.method==='GET'&&path==='/v1/devices/pairings'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        return reply(res,200,{requests:store.takePairRequests(auth.id,now())});
      }
      if(req.method==='POST'&&path==='/v1/commands'){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        let c;try{c=parseCommandRequest(await body(req));}catch{return reply(res,400,{error:'invalid_request'});}
        if(!devices.allowed(tenant).has(c.deviceId)||!store.visibleTo(c.deviceId,auth.id))return reply(res,404,{error:'unknown_target'});
        if(!c.signed&&store.requiresSigned(c.deviceId))return reply(res,409,{error:'e2ee_required'});
        const result=store.queueCommand(c,auth.id,now());
        if(result!=='ok')return reply(res,{remote_control_off:403,unknown_target:404,duplicate:409,queue_full:429,expired:410}[result]??400,{error:result});
        wake(c.deviceId);
        return reply(res,202,{commandId:c.commandId});
      }
      if(req.method==='GET'&&path==='/v1/devices/commands'){
        // PC long-poll: answers at once when commands wait, else within LONG_POLL_MS.
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        const id=auth.id;
        let commands=store.takeCommands(id,now());
        if(!commands.length){
          await new Promise(resolve=>{
            const done=()=>{clearTimeout(timer);resolve();};
            const timer=setTimeout(()=>{waiters.get(id)?.delete(done);resolve();},LONG_POLL_MS);
            if(!waiters.has(id))waiters.set(id,new Set());
            waiters.get(id).add(done);
            req.on('close',done);
          });
          if(res.destroyed)return;
          commands=store.takeCommands(id,now());
        }
        return reply(res,200,{commands});
      }
      if(req.method==='POST'&&path==='/v1/devices/diffs'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        let d;try{d=parseDiffUpload(await body(req));}catch{return reply(res,400,{error:'invalid_request'});}
        return store.saveDiff(auth.id,d,now())?reply(res,200,{ok:true}):reply(res,404,{error:'unknown_command'});
      }
      if(req.method==='POST'&&path==='/v1/devices/transcripts'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        let t;try{t=parseTranscriptUpload(await body(req));}catch{return reply(res,400,{error:'invalid_request'});}
        return store.saveTranscript(auth.id,t,now())?reply(res,200,{ok:true}):reply(res,404,{error:'unknown_command'});
      }
      if(req.method==='GET'&&path.startsWith('/v1/transcripts/')){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        const id=path.slice('/v1/transcripts/'.length);
        if(!/^[0-9a-f-]{36}$/.test(id))return reply(res,400,{error:'invalid_request'});
        const r=store.readTranscript(id,auth.id,now());return reply(res,r.status,r.body);
      }
      if(req.method==='GET'&&path.startsWith('/v1/diffs/')){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        const id=path.slice('/v1/diffs/'.length);
        if(!/^[0-9a-f-]{36}$/.test(id))return reply(res,400,{error:'invalid_request'});
        const r=store.readDiff(id,auth.id,now());return reply(res,r.status,r.body);
      }
      if(req.method==='GET'&&path==='/v1/activity'){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        return reply(res,200,{mode:'self-hosted',events:store.activity(devices.allowed(tenant),at,auth.id)});
      }
      return reply(res,404,{error:'not_found'});
    }catch(e){if(!res.headersSent&&!res.destroyed)reply(res,e.message==='body_too_large'?413:400,{error:'invalid_or_unavailable'});}
  });
  const timer=setInterval(()=>{try{store.prune(devices.allowed(),now());}catch{console.error('Snapshot retention maintenance failed');}},3600000);timer.unref();server.on('close',()=>clearInterval(timer));
  return server;
}
