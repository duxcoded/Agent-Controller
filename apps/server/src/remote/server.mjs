import {createServer} from 'node:http';
import {createHmac,createHash} from 'node:crypto';
// Push notifications are a Cloud feature: the open-source relay ships without push.mjs.
const pushModule=await import('./push.mjs').catch(()=>null);
import {Pairing} from './pairing.mjs';
import {DevicePairing,DEVICE_UUID} from './device-pairing.mjs';
import {authenticate,parseEnrollment} from './auth.mjs';
import {parseHeartbeat,parseDecision,parseAwayRequest,parseCommandRequest,parseDiffUpload,parseTranscriptUpload,parseDeskUpload,MAX_DIFF} from '../../../../packages/protocol/src/index.mjs';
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
 * `turn` (optional) = {secret, urls, ttlMs}: short-lived TURN credentials for remote desktop
 * (coturn `use-auth-secret`, docs/remote-desktop/10 §5). Without it the TURN routes answer 503.
 */
export const TURN_ISSUES_PER_HOUR=10;
/** coturn REST credential: username "<expiry s>:<stable id>" (coturn applies user-quota to the part
 *  after ':', so the quota is per device), password = base64(HMAC-SHA1(secret, username)). */
export function turnCredential(secret,role,id,at,ttlMs){
  const expiry=Math.floor((at+ttlMs)/1000);
  const username=expiry+':'+createHash('sha256').update(role+':'+id).digest('hex').slice(0,16);
  return {username,password:createHmac('sha1',secret).update(username).digest('base64'),expiresAt:expiry*1000};
}
/** Remote desktop TURN from the environment (optional): PYGG_TURN_SECRET is coturn's
 *  static-auth-secret (never logged), PYGG_TURN_URLS a comma list of turn: URLs. */
export function turnFromEnv(env){
  const secret=env.PYGG_TURN_SECRET,urls=(env.PYGG_TURN_URLS??'').split(',').map(u=>u.trim()).filter(Boolean);
  if(!secret)return null;
  if(secret.length<16||!urls.length||urls.length>4||!urls.every(u=>/^turns?:[A-Za-z0-9.:\[\]-]{1,200}(\?transport=(udp|tcp))?$/.test(u)))throw Error('Invalid TURN configuration');
  return {secret,urls,ttlMs:3600000};
}
export function createRemoteRelay({enrollment,store,now=Date.now,pushEnabled=false,sendPush=null,limitsFor=null,turn=null}){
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
  // Phones waiting for a remote desktop answer, by commandId.
  const deskWaiters=new Map();
  const wakeDesk=id=>{for(const fn of deskWaiters.get(id)??[])fn();deskWaiters.delete(id);};
  const turnIssued=new Map();
  function turnBudget(key,at){
    const recent=(turnIssued.get(key)??[]).filter(t=>t>at-3600000);
    if(recent.length>=TURN_ISSUES_PER_HOUR)return false;
    recent.push(at);turnIssued.set(key,recent);
    if(turnIssued.size>10000)for(const [k,v] of turnIssued)if(!v.some(t=>t>at-3600000))turnIssued.delete(k);
    return true;
  }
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
        if(result!=='ok')return reply(res,{remote_control_off:403,remote_desktop_off:403,rate_limit:429,unknown_target:404,duplicate:409,queue_full:429,expired:410}[result]??400,{error:result});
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
      // Remote desktop (docs/remote-desktop/10): the PC's sealed answer to a desk.open, and the phone's long-poll for it.
      if(req.method==='POST'&&path==='/v1/devices/desk'){
        if(auth.role!=='device')return reply(res,403,{error:'wrong_scope'});
        if(req.headers['content-type']!=='application/json')return reply(res,415,{error:'unsupported_media_type'});
        let d;try{d=parseDeskUpload(await body(req));}catch{return reply(res,400,{error:'invalid_request'});}
        if(!store.saveDesk(auth.id,d,now()))return reply(res,404,{error:'unknown_command'});
        wakeDesk(d.commandId);
        return reply(res,200,{ok:true});
      }
      if(req.method==='GET'&&path.startsWith('/v1/desk/')){
        if(auth.role!=='viewer')return reply(res,403,{error:'wrong_scope'});
        const id=path.slice('/v1/desk/'.length);
        if(!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(id))return reply(res,400,{error:'invalid_request'});
        let r=store.takeDesk(id,auth.id,now());
        if(r.status===404&&r.body.error==='not_ready'){
          // At most 4 waiting phones per command (one is normal).
          if((deskWaiters.get(id)?.size??0)>=4)return reply(res,429,{error:'rate_limit'});
          await new Promise(resolve=>{
            const done=()=>{clearTimeout(timer);resolve();};
            const timer=setTimeout(()=>{deskWaiters.get(id)?.delete(done);resolve();},LONG_POLL_MS);
            if(!deskWaiters.has(id))deskWaiters.set(id,new Set());
            deskWaiters.get(id).add(done);
            req.on('close',done);
          });
          if(res.destroyed)return;
          r=store.takeDesk(id,auth.id,now());
        }
        return reply(res,r.status,r.body);
      }
      // Short-lived TURN credentials for a paired phone or PC with Remote Desktop on. The relay
      // credential is a bearer token: accepted risk for the internal trial (docs/remote-desktop/10, after round 9 item 9).
      if(req.method==='POST'&&(path==='/v1/turn'||path==='/v1/devices/turn')){
        if(auth.role!==(path==='/v1/turn'?'viewer':'device'))return reply(res,403,{error:'wrong_scope'});
        if(!turn)return reply(res,503,{error:'turn_unavailable'});
        const at=now();
        const eligible=auth.role==='device'?store.deskOn(auth.id,at):[...devices.allowed(tenant)].some(d=>store.visibleTo(d,auth.id)&&store.deskOn(d,at));
        if(!eligible)return reply(res,403,{error:'remote_desktop_off'});
        if(!turnBudget(auth.role+':'+auth.id,at))return reply(res,429,{error:'rate_limit'});
        const c=turnCredential(turn.secret,auth.role,auth.id,at,turn.ttlMs);
        return reply(res,200,{urls:turn.urls,username:c.username,password:c.password,expiresAt:c.expiresAt});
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
