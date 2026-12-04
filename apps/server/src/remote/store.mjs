import {DatabaseSync} from 'node:sqlite';
import {parseHeartbeat,validAnswers,COMMAND_TTL_MS} from '../../../../packages/protocol/src/index.mjs';
import {RUN_AGENTS,DESK_TYPES} from '../../../../packages/protocol/src/control.mjs';
/** Remote desktop: a sealed answer waits this long for its phone, and is handed over once. */
export const DESK_REPLY_TTL_MS=60000;
/** `desk.open` per phone per PC per minute. */
export const DESK_OPENS_PER_MINUTE=6;
/** Activity kept per PC (7 days at most), so one busy PC never pushes out another's history. */
export const ACTIVITY_PER_DEVICE=2000;
/** Hard bound for the whole table, far above normal use. */
const ACTIVITY_TOTAL=200000;
const inList=ids=>ids.length?ids.map(()=>'?').join(','):'NULL';
import {freshQuota} from '../../../../packages/protocol/src/quota.mjs';
import {ageSessionSnapshot} from '../../../../packages/protocol/src/session-snapshot.mjs';
/** No heartbeat for this long = the PC is offline (agents send one at least every 20 s). */
export const OFFLINE_MS=120000;
/** Pairing requests wait at most as long as the QR they answer (docs/51). */
const PAIR_TTL_MS=5*60*1000;
/** Signed PC with a phone list: only those phones. Otherwise every phone on the relay. */
export function visibleFor(heartbeat,viewerId){return !(heartbeat?.signed===true&&Array.isArray(heartbeat.viewers))||heartbeat.viewers.includes(viewerId);}
export class RemoteStore{
  constructor(path){
    this.db=new DatabaseSync(path);
    try{
      this.db.exec('PRAGMA busy_timeout=3000; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;');
      const version=this.db.prepare('PRAGMA user_version').get().user_version;
      if(![0,1,2,3,4,5,6,7,8,9,10,11,12,13,14].includes(version))throw Error('unsupported schema');
      this.db.exec('BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS devices(device_id TEXT PRIMARY KEY,last_seen INTEGER NOT NULL,heartbeat TEXT NOT NULL); CREATE TABLE IF NOT EXISTS viewer_grants(hash TEXT PRIMARY KEY,issued_at INTEGER NOT NULL,expires_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS paired_viewers(id TEXT PRIMARY KEY,hash TEXT NOT NULL UNIQUE,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS activity(id INTEGER PRIMARY KEY AUTOINCREMENT,device_id TEXT NOT NULL,received_at INTEGER NOT NULL,payload TEXT NOT NULL); CREATE INDEX IF NOT EXISTS activity_device ON activity(device_id,id); CREATE TABLE IF NOT EXISTS push_registrations(viewer_id TEXT PRIMARY KEY,token TEXT NOT NULL UNIQUE,expires_at INTEGER NOT NULL,cursor INTEGER NOT NULL,next_attempt INTEGER NOT NULL,failures INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS device_grants(hash TEXT PRIMARY KEY,issued_at INTEGER NOT NULL,expires_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS paired_devices(device_id TEXT PRIMARY KEY,hash TEXT NOT NULL UNIQUE,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS approval_decisions(approval_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,behavior TEXT NOT NULL,decided_by TEXT NOT NULL,decided_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS device_away(device_id TEXT PRIMARY KEY,on_away INTEGER NOT NULL,changed_at INTEGER NOT NULL,changed_by TEXT NOT NULL); CREATE TABLE IF NOT EXISTS offline_notices(device_id TEXT PRIMARY KEY,last_seen INTEGER NOT NULL); COMMIT;');
      // v8: answers for AskUserQuestion decisions (JSON, only with behavior=allow).
      if(!this.db.prepare('PRAGMA table_info(approval_decisions)').all().some(c=>c.name==='answers'))this.db.exec('ALTER TABLE approval_decisions ADD COLUMN answers TEXT');
      // Always allow: the scope the phone picked (one the PC offered).
      if(!this.db.prepare('PRAGMA table_info(approval_decisions)').all().some(c=>c.name==='remember'))this.db.exec('ALTER TABLE approval_decisions ADD COLUMN remember TEXT');
      // v9: remote-control commands. The prompt is dropped from `payload` once delivered.
      this.db.exec('CREATE TABLE IF NOT EXISTS commands(command_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,viewer_id TEXT NOT NULL,type TEXT NOT NULL,payload TEXT,created_at INTEGER NOT NULL,expires_at INTEGER NOT NULL,delivered_at INTEGER,result TEXT,finished_at INTEGER); CREATE INDEX IF NOT EXISTS commands_device ON commands(device_id,created_at); PRAGMA user_version=9;');
      // v10: requested file diffs (FR-08), kept 10 minutes.
      this.db.exec('CREATE TABLE IF NOT EXISTS diffs(command_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,file TEXT NOT NULL,text TEXT NOT NULL,truncated INTEGER NOT NULL,created_at INTEGER NOT NULL); PRAGMA user_version=10;');
      // v11: chat transcripts on request, kept 10 minutes.
      this.db.exec('CREATE TABLE IF NOT EXISTS transcripts(command_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,body TEXT NOT NULL,created_at INTEGER NOT NULL); PRAGMA user_version=11;');
      // v12: end-to-end pairing mailbox (docs/51): opaque phone requests, kept 5 minutes.
      this.db.exec('CREATE TABLE IF NOT EXISTS pair_requests(id INTEGER PRIMARY KEY AUTOINCREMENT,device_id TEXT NOT NULL,viewer_id TEXT NOT NULL,request TEXT NOT NULL,created_at INTEGER NOT NULL); PRAGMA user_version=12;');
      // v13: phone logins a PC created through its "Add a phone" QR, so that PC can sign them out.
      if(!this.db.prepare('PRAGMA table_info(viewer_grants)').all().some(c=>c.name==='issued_by'))this.db.exec('ALTER TABLE viewer_grants ADD COLUMN issued_by TEXT');
      if(!this.db.prepare('PRAGMA table_info(paired_viewers)').all().some(c=>c.name==='issued_by'))this.db.exec('ALTER TABLE paired_viewers ADD COLUMN issued_by TEXT');
      this.db.exec('PRAGMA user_version=13;');
      // v14: an optional tenant label on PC and phone logins (null on a self-hosted relay). A phone
      // sees and commands only PCs with the same label; a hosted service sets it per account.
      for(const t of ['device_grants','paired_devices','viewer_grants','paired_viewers'])if(!this.db.prepare(`PRAGMA table_info(${t})`).all().some(c=>c.name==='tenant'))this.db.exec(`ALTER TABLE ${t} ADD COLUMN tenant TEXT`);
      this.db.exec('PRAGMA user_version=14;');
      // Additive, no version change (an older v14 relay still opens the file):
      // which code connected which PC (kept 1 hour), so a hosted dashboard can tell its own code
      // was redeemed; when the history caps last dropped rows of a PC; and a time index.
      this.db.exec('CREATE TABLE IF NOT EXISTS device_claims(hash TEXT PRIMARY KEY,device_id TEXT NOT NULL,claimed_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS desk_replies(command_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,body TEXT NOT NULL,created_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS activity_trims(device_id TEXT PRIMARY KEY,trimmed_until INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS activity_device_time ON activity(device_id,received_at);');
    }catch(e){this.db.close();throw e;}
  }
  save(heartbeat,now){
    const v=parseHeartbeat(heartbeat);
    this.db.exec('BEGIN IMMEDIATE');
    try{
      const previous=this.db.prepare('SELECT * FROM devices WHERE device_id=?').get(v.deviceId);
      const last=previous?parseHeartbeat(JSON.parse(previous.heartbeat)):null;
      if(previous&&now<previous.last_seen){this.db.exec('ROLLBACK');return;}
      const insert=this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)');
      // A PC that requires signatures (docs/51 step 5): its name is not kept, and the plaintext
      // the relay held from before is dropped the moment it switches.
      const record=event=>insert.run(v.deviceId,now,JSON.stringify(v.signed?event:{deviceName:v.name,...event}));
      if(v.signed&&last&&!last.signed)this.purgePlaintext(v.deviceId);
      // Rows written before the relay stopped keeping names (a no-op once done).
      if(v.signed)this.db.prepare("UPDATE activity SET payload=json_remove(payload,'$.deviceName') WHERE device_id=? AND json_extract(payload,'$.deviceName') IS NOT NULL").run(v.deviceId);
      if(!previous)record({kind:'device_first_seen'});
      else if(now-previous.last_seen>=60000)record({kind:'device_reconnected'});
      const prior=new Map((last?.sessions??[]).map(s=>[s.sessionKey,s]));
      for(const s of v.sessions??[]){
        if(s.freshness!=='observed'||s.status==='unknown'||s.lastObservedAt>now+30000||now-s.lastObservedAt>=120000)continue;
        const p=prior.get(s.sessionKey);
        if(p&&(s.lastObservedAt<p.lastObservedAt||s.status===p.lastKnownStatus))continue;
        // `previous` lets push tell a finished turn (running -> idle) from a session that was already idle.
        record({kind:'session_observed',sessionKey:s.sessionKey,status:s.status,previous:p?.lastKnownStatus??null,provider:s.provider??null,host:s.host??null,observedAt:s.lastObservedAt});
      }
      // Task queue transitions: a task finishing, and a folder's queue running empty.
      const priorTasks=new Map((last?.queues??[]).flatMap(q=>q.tasks.map(t=>[t.taskId,t.state])));
      for(const q of v.queues??[]){
        for(const t of q.tasks){
          const was=priorTasks.get(t.taskId);
          if(was&&was!==t.state&&['done','failed','interrupted'].includes(t.state))record({kind:'task_finished',ok:t.state==='done',state:t.state,workspaceId:q.workspaceId});
        }
        const hadWork=(last?.queues??[]).find(p=>p.workspaceId===q.workspaceId)?.tasks.some(t=>t.state==='queued'||t.state==='running');
        const hasWork=q.tasks.some(t=>t.state==='queued'||t.state==='running');
        if(hadWork&&!hasWork&&!q.paused)record({kind:'queue_done',workspaceId:q.workspaceId});
      }
      // Latest test/build per project changed: record it (no output, no project path).
      const priorChecks=new Map((last?.projects??[]).map(p=>[p.projectId,p.lastCheck?.at]));
      for(const p of v.projects??[]){
        if(p.lastCheck&&priorChecks.has(p.projectId)&&priorChecks.get(p.projectId)!==p.lastCheck.at)record({kind:'check_finished',projectId:p.projectId,checkKind:p.lastCheck.kind,tool:p.lastCheck.tool,ok:p.lastCheck.ok});
      }
      // A device only reports `away` right after a local change (PC prompt or desktop toggle);
      // the relay stamps it with its own clock so PC clock skew cannot reorder changes.
      if(v.away){
        const cur=this.away(v.deviceId);
        if(cur.on!==v.away.on){this.setAway(v.deviceId,v.away.on,now,'device');record({kind:'away_changed',on:v.away.on,by:'device'});}
      }
      this.db.prepare('DELETE FROM approval_decisions WHERE decided_at<?').run(now-3600000);
      // Results of remote-control commands this PC ran (only for its own delivered commands).
      for(const r of v.commandResults??[]){
        const c=this.db.prepare('SELECT type,result FROM commands WHERE command_id=? AND device_id=? AND delivered_at IS NOT NULL').get(r.commandId,v.deviceId);
        if(!c||c.result)continue;
        this.db.prepare('UPDATE commands SET result=?,finished_at=? WHERE command_id=?').run(JSON.stringify(r),now,r.commandId);
        record({kind:'command_finished',type:c.type,ok:r.ok,...(r.error?{error:r.error}:{})});
      }
      this.db.prepare('DELETE FROM commands WHERE created_at<?').run(now-3600000);
      this.db.prepare('INSERT INTO devices VALUES(?,?,?) ON CONFLICT(device_id) DO UPDATE SET last_seen=excluded.last_seen,heartbeat=excluded.heartbeat').run(v.deviceId,now,JSON.stringify(v));
      this.db.prepare('DELETE FROM activity WHERE received_at<?').run(now-7*86400000);
      // History caps. Rows they drop are recorded (newest dropped time per PC), so a reader can say
      // when its period is incomplete; the 7-day age limit above is not a gap and is not recorded.
      const trim=this.db.prepare('INSERT INTO activity_trims VALUES(?,?) ON CONFLICT(device_id) DO UPDATE SET trimmed_until=max(trimmed_until,excluded.trimmed_until)');
      const perDevice='SELECT id FROM activity WHERE device_id=? ORDER BY id DESC LIMIT -1 OFFSET ?';
      const dropped=this.db.prepare(`SELECT max(received_at) AS at FROM activity WHERE id IN (${perDevice})`).get(v.deviceId,ACTIVITY_PER_DEVICE).at;
      if(dropped!=null){trim.run(v.deviceId,dropped);this.db.prepare(`DELETE FROM activity WHERE id IN (${perDevice})`).run(v.deviceId,ACTIVITY_PER_DEVICE);}
      const overall='SELECT id FROM activity ORDER BY id DESC LIMIT -1 OFFSET ?';
      const droppedAll=this.db.prepare(`SELECT device_id,max(received_at) AS at FROM activity WHERE id IN (${overall}) GROUP BY device_id`).all(ACTIVITY_TOTAL);
      if(droppedAll.length){for(const r of droppedAll)trim.run(r.device_id,r.at);this.db.prepare(`DELETE FROM activity WHERE id IN (${overall})`).run(ACTIVITY_TOTAL);}
      this.db.exec('COMMIT');
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /**
   * A PC that stopped sending heartbeats for OFFLINE_MS gets one `device_offline` activity per
   * silence (not again until it reports and goes silent again). `active` counts sessions that were
   * running or waiting in its last heartbeat, so push can tell "PC switched off" from "agents cut off".
   */
  markOffline(allowed,now){
    const rows=this.db.prepare('SELECT d.device_id,d.last_seen,d.heartbeat,n.last_seen AS noticed FROM devices d LEFT JOIN offline_notices n ON n.device_id=d.device_id WHERE d.last_seen<? AND d.last_seen>?').all(now-OFFLINE_MS,now-86400000);
    let marked=0;
    for(const row of rows){
      if(!allowed.has(row.device_id)||row.noticed===row.last_seen)continue;
      const h=parseHeartbeat(JSON.parse(row.heartbeat));
      const active=(h.sessions??[]).filter(s=>s.freshness==='observed'&&['running','starting','waiting_approval','waiting_input'].includes(s.status)).length;
      this.db.exec('BEGIN IMMEDIATE');
      try{
        this.db.prepare('INSERT INTO offline_notices VALUES(?,?) ON CONFLICT(device_id) DO UPDATE SET last_seen=excluded.last_seen').run(row.device_id,row.last_seen);
        this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(row.device_id,now,JSON.stringify({...(h.signed?{}:{deviceName:h.name}),kind:'device_offline',lastSeen:row.last_seen,active}));
        this.db.exec('COMMIT');marked++;
      }catch(e){this.db.exec('ROLLBACK');throw e;}
    }
    return marked;
  }
  /** Name from the PC's latest heartbeat, for activity rows written outside a heartbeat. */
  deviceName(deviceId){return this.latest(deviceId)?.heartbeat.name??'PC';}
  latest(deviceId){
    const row=this.db.prepare('SELECT heartbeat,last_seen FROM devices WHERE device_id=?').get(deviceId);
    return row?{heartbeat:parseHeartbeat(JSON.parse(row.heartbeat)),lastSeen:row.last_seen}:null;
  }
  /** Phone -> PC command. Only for a PC that switched Remote control on and only for its own targets. */
  /** Does this PC require end-to-end signed commands (its latest heartbeat says so)? */
  requiresSigned(deviceId){return this.latest(deviceId)?.heartbeat?.signed===true;}
  queueCommand(c,viewerId,now){
    if(c.signed)return this.queueSigned(c,viewerId,now);
    const last=this.latest(c.deviceId);
    // Diffs only need project sharing (read-only); every other command needs Remote control.
    if(c.type==='transcript'||c.type==='continue'){
      if(!last||now-last.lastSeen>=60000)return 'remote_control_off';
      const s=(last.heartbeat.sessions??[]).find(x=>x.sessionKey===c.sessionKey);
      if(!s||!RUN_AGENTS.includes(s.provider))return 'unknown_target';
      if(c.type==='continue'&&s.canContinue!==true)return last.heartbeat.remoteControl===true?'unknown_target':'remote_control_off';
    }else if(c.type==='diff'){
      if(!last||now-last.lastSeen>=60000)return 'remote_control_off';
      const project=(last.heartbeat.projects??[]).find(p=>p.projectId===c.projectId);
      if(!project||!project.files.some(f=>f.path===c.file))return 'unknown_target';
    }else if(!last||last.heartbeat.remoteControl!==true||now-last.lastSeen>=60000)return 'remote_control_off';
    const h=last.heartbeat;
    if(c.type==='start'&&!(h.workspaces??[]).some(w=>w.id===c.workspaceId))return 'unknown_target';
    if(['enqueue','pause','resume'].includes(c.type)&&!(h.workspaces??[]).some(w=>w.id===c.workspaceId))return 'unknown_target';
    if(['cancel','move'].includes(c.type)&&!(h.queues??[]).some(q=>q.tasks.some(t=>t.taskId===c.taskId)))return 'unknown_target';
    if(['prompt','stop'].includes(c.type)&&!(h.managed??[]).some(m=>m.managedId===c.managedId))return 'unknown_target';
    this.db.exec('BEGIN IMMEDIATE');
    try{
      if(this.db.prepare('SELECT 1 FROM commands WHERE command_id=?').get(c.commandId)){this.db.exec('ROLLBACK');return 'duplicate';}
      const waiting=this.db.prepare('SELECT count(*) AS n FROM commands WHERE device_id=? AND delivered_at IS NULL AND expires_at>?').get(c.deviceId,now).n;
      if(waiting>=10){this.db.exec('ROLLBACK');return 'queue_full';}
      const {deviceId,commandId,type,...rest}=c;
      this.db.prepare('INSERT INTO commands(command_id,device_id,viewer_id,type,payload,created_at,expires_at) VALUES(?,?,?,?,?,?,?)').run(commandId,deviceId,viewerId,type,JSON.stringify(rest),now,now+COMMAND_TTL_MS);
      this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(deviceId,now,JSON.stringify({deviceName:this.deviceName(deviceId),kind:type==='continue'?'session_continued':'command_sent',type}));
      this.db.exec('COMMIT');return 'ok';
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** Hand pending commands to the PC once; the prompt text is not kept after delivery. */
  /** Signed commands carry their targets encrypted, so only type-level checks are possible here;
   *  the PC verifies the signature and enforces everything else (docs/51 step 3). */
  queueSigned(c,viewerId,now){
    const last=this.latest(c.deviceId);
    if(!last||now-last.lastSeen>=60000)return 'remote_control_off';
    // Remote desktop has its own switch on the PC, separate from Remote control.
    if(DESK_TYPES.includes(c.type)){if(last.heartbeat.remoteDesktop!==true)return 'remote_desktop_off';}
    else if(!['diff','transcript','continue','decide','away'].includes(c.type)&&last.heartbeat.remoteControl!==true)return 'remote_control_off';
    if(c.expires<=now)return 'expired';
    if(c.type==='desk.open'&&this.db.prepare("SELECT count(*) AS n FROM commands WHERE device_id=? AND viewer_id=? AND type='desk.open' AND created_at>?").get(c.deviceId,viewerId,now-60000).n>=DESK_OPENS_PER_MINUTE)return 'rate_limit';
    this.db.exec('BEGIN IMMEDIATE');
    try{
      if(this.db.prepare('SELECT 1 FROM commands WHERE command_id=?').get(c.commandId)){this.db.exec('ROLLBACK');return 'duplicate';}
      const waiting=this.db.prepare('SELECT count(*) AS n FROM commands WHERE device_id=? AND delivered_at IS NULL AND expires_at>?').get(c.deviceId,now).n;
      if(waiting>=10){this.db.exec('ROLLBACK');return 'queue_full';}
      const {createdAt,expires,viewer,ct,sig}=c;
      this.db.prepare('INSERT INTO commands(command_id,device_id,viewer_id,type,payload,created_at,expires_at) VALUES(?,?,?,?,?,?,?)').run(c.commandId,c.deviceId,viewerId,c.type,JSON.stringify({signed:{createdAt,expires,viewer,ct,sig}}),now,Math.min(expires,now+COMMAND_TTL_MS));
      this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(c.deviceId,now,JSON.stringify({deviceName:this.deviceName(c.deviceId),kind:c.type==='continue'?'session_continued':'command_sent',type:c.type}));
      this.db.exec('COMMIT');return 'ok';
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  takeCommands(deviceId,now){
    this.db.exec('BEGIN IMMEDIATE');
    try{
      const rows=this.db.prepare('SELECT * FROM commands WHERE device_id=? AND delivered_at IS NULL AND expires_at>? ORDER BY created_at LIMIT 10').all(deviceId,now);
      // Signed commands go to the PC exactly as the phone signed them.
      const out=rows.map(r=>{const p=JSON.parse(r.payload);return p.signed?{deviceId,commandId:r.command_id,type:r.type,...p.signed}:{commandId:r.command_id,type:r.type,...p,createdAt:r.created_at,expiresAt:r.expires_at};});
      const done=this.db.prepare('UPDATE commands SET delivered_at=?,payload=NULL WHERE command_id=?');
      for(const r of rows)done.run(now,r.command_id);
      this.db.exec('COMMIT');return out;
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** PC uploads a diff for a delivered `diff` command of its own. */
  saveDiff(deviceId,d,now){
    const c=this.db.prepare("SELECT 1 FROM commands WHERE command_id=? AND device_id=? AND type='diff' AND delivered_at IS NOT NULL").get(d.commandId,deviceId);
    if(!c)return false;
    this.db.prepare('DELETE FROM diffs WHERE created_at<?').run(now-600000);
    // Sealed to the phone that asked (docs/51 step 4): stored as is, file left empty.
    if(d.sealed)this.db.prepare('INSERT OR REPLACE INTO diffs VALUES(?,?,?,?,?,?)').run(d.commandId,deviceId,'',JSON.stringify({commandId:d.commandId,sealed:d.sealed,sig:d.sig}),0,now);
    else this.db.prepare('INSERT OR REPLACE INTO diffs VALUES(?,?,?,?,?,?)').run(d.commandId,deviceId,d.file,d.text,d.truncated?1:0,now);
    this.db.prepare("UPDATE commands SET result=?,finished_at=? WHERE command_id=?").run(JSON.stringify({commandId:d.commandId,ok:true}),now,d.commandId);
    return true;
  }
  /** PC uploads a chat for a delivered `transcript` command of its own. */
  /** A phone's sealed pairing request for one PC. At most 4 waiting per PC and 2 per phone. */
  addPairRequest(deviceId,viewerId,request,now){
    this.db.prepare('DELETE FROM pair_requests WHERE created_at<=?').run(now-PAIR_TTL_MS);
    const perDevice=this.db.prepare('SELECT count(*) AS n FROM pair_requests WHERE device_id=?').get(deviceId).n;
    const perViewer=this.db.prepare('SELECT count(*) AS n FROM pair_requests WHERE device_id=? AND viewer_id=?').get(deviceId,viewerId).n;
    if(perDevice>=4||perViewer>=2)return false;
    this.db.prepare('INSERT INTO pair_requests(device_id,viewer_id,request,created_at) VALUES(?,?,?,?)').run(deviceId,viewerId,request,now);
    return true;
  }
  /** The PC takes its waiting requests; each is delivered once. */
  takePairRequests(deviceId,now){
    this.db.exec('BEGIN IMMEDIATE');
    try{
      this.db.prepare('DELETE FROM pair_requests WHERE created_at<=?').run(now-PAIR_TTL_MS);
      const rows=this.db.prepare('SELECT viewer_id,request FROM pair_requests WHERE device_id=? ORDER BY id').all(deviceId);
      this.db.prepare('DELETE FROM pair_requests WHERE device_id=?').run(deviceId);
      this.db.exec('COMMIT');
      // The viewer id lets the PC sign that phone out later, if the PC created its login.
      return rows.map(r=>({viewerId:r.viewer_id,request:r.request}));
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  saveTranscript(deviceId,t,now){
    const c=this.db.prepare("SELECT 1 FROM commands WHERE command_id=? AND device_id=? AND type='transcript' AND delivered_at IS NOT NULL").get(t.commandId,deviceId);
    if(!c)return false;
    this.db.prepare('DELETE FROM transcripts WHERE created_at<?').run(now-600000);
    this.db.prepare('INSERT OR REPLACE INTO transcripts VALUES(?,?,?,?)').run(t.commandId,deviceId,JSON.stringify(t.sealed?{commandId:t.commandId,sealed:t.sealed,sig:t.sig}:{messages:t.messages,truncated:t.truncated}),now);
    this.db.prepare('UPDATE commands SET result=?,finished_at=? WHERE command_id=?').run(JSON.stringify({commandId:t.commandId,ok:true}),now,t.commandId);
    return true;
  }
  /** PC uploads the sealed answer to a delivered `desk.open` of its own; the first one counts. */
  saveDesk(deviceId,d,now){
    const c=this.db.prepare("SELECT 1 FROM commands WHERE command_id=? AND device_id=? AND type='desk.open' AND delivered_at IS NOT NULL AND result IS NULL AND created_at>?").get(d.commandId,deviceId,now-DESK_REPLY_TTL_MS);
    if(!c)return false;
    this.db.prepare('DELETE FROM desk_replies WHERE created_at<?').run(now-DESK_REPLY_TTL_MS);
    const r=this.db.prepare('INSERT OR IGNORE INTO desk_replies VALUES(?,?,?,?)').run(d.commandId,deviceId,JSON.stringify({commandId:d.commandId,sealed:d.sealed,sig:d.sig}),now);
    if(!r.changes)return false;
    this.db.prepare('UPDATE commands SET result=?,finished_at=? WHERE command_id=? AND result IS NULL').run(JSON.stringify({commandId:d.commandId,ok:true}),now,d.commandId);
    return true;
  }
  /** Only the phone that sent the `desk.open`, once, within DESK_REPLY_TTL_MS. */
  takeDesk(commandId,viewerId,now){
    const c=this.db.prepare("SELECT viewer_id FROM commands WHERE command_id=? AND type='desk.open'").get(commandId);
    if(!c)return {status:404,body:{error:'not_found'}};
    if(c.viewer_id!==viewerId)return {status:403,body:{error:'wrong_viewer'}};
    this.db.exec('BEGIN IMMEDIATE');
    try{
      const d=this.db.prepare('SELECT * FROM desk_replies WHERE command_id=?').get(commandId);
      if(!d){this.db.exec('COMMIT');return {status:404,body:{error:'not_ready'}};}
      this.db.prepare('DELETE FROM desk_replies WHERE command_id=?').run(commandId);
      this.db.exec('COMMIT');
      if(now-d.created_at>DESK_REPLY_TTL_MS)return {status:410,body:{error:'expired'}};
      return {status:200,body:JSON.parse(d.body)};
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** Is this PC online with Remote Desktop on (latest heartbeat)? */
  deskOn(deviceId,now){const l=this.latest(deviceId);return !!l&&now-l.lastSeen<60000&&l.heartbeat.remoteDesktop===true;}
  readTranscript(commandId,viewerId,now){
    const c=this.db.prepare("SELECT viewer_id FROM commands WHERE command_id=? AND type='transcript'").get(commandId);
    if(!c)return {status:404,body:{error:'not_found'}};
    if(c.viewer_id!==viewerId)return {status:403,body:{error:'wrong_viewer'}};
    const t=this.db.prepare('SELECT * FROM transcripts WHERE command_id=?').get(commandId);
    if(!t)return {status:404,body:{error:'not_ready'}};
    if(now-t.created_at>600000){this.db.prepare('DELETE FROM transcripts WHERE command_id=?').run(commandId);return {status:410,body:{error:'expired'}};}
    return {status:200,body:JSON.parse(t.body)};
  }
  /** Only the phone that asked may read it, for 10 minutes. */
  readDiff(commandId,viewerId,now){
    const c=this.db.prepare("SELECT viewer_id FROM commands WHERE command_id=? AND type='diff'").get(commandId);
    if(!c)return {status:404,body:{error:'not_found'}};
    if(c.viewer_id!==viewerId)return {status:403,body:{error:'wrong_viewer'}};
    const d=this.db.prepare('SELECT * FROM diffs WHERE command_id=?').get(commandId);
    if(!d)return {status:404,body:{error:'not_ready'}};
    if(now-d.created_at>600000){this.db.prepare('DELETE FROM diffs WHERE command_id=?').run(commandId);return {status:410,body:{error:'expired'}};}
    return {status:200,body:d.file===''?JSON.parse(d.text):{file:d.file,text:d.text,truncated:d.truncated===1}};
  }
  /** What this phone asked recently, with outcome. */
  recentCommands(deviceId,viewerId,now){
    return this.db.prepare('SELECT * FROM commands WHERE device_id=? AND viewer_id=? AND created_at>? ORDER BY created_at DESC LIMIT 10').all(deviceId,viewerId,now-3600000).map(r=>{
      const res=r.result?JSON.parse(r.result):null;
      const state=res?(res.ok?'done':'failed'):r.delivered_at?'delivered':r.expires_at<=now?'expired':'queued';
      return {commandId:r.command_id,type:r.type,createdAt:r.created_at,state,error:res?.error??(state==='expired'?'expired':null),managedId:res?.managedId??(r.payload?JSON.parse(r.payload).managedId??null:null)};
    });
  }
  away(deviceId){
    const row=this.db.prepare('SELECT on_away,changed_at FROM device_away WHERE device_id=?').get(deviceId);
    return row?{on:row.on_away===1,changedAt:row.changed_at}:{on:false,changedAt:null};
  }
  setAway(deviceId,on,now,by){
    this.db.prepare('INSERT INTO device_away VALUES(?,?,?,?) ON CONFLICT(device_id) DO UPDATE SET on_away=excluded.on_away,changed_at=excluded.changed_at,changed_by=excluded.changed_by').run(deviceId,on?1:0,now,by);
    return this.away(deviceId);
  }
  /** Viewer sets away for one PC. */
  changeAway(deviceId,on,now,viewerId){
    this.db.exec('BEGIN IMMEDIATE');
    try{
      const before=this.away(deviceId),after=this.setAway(deviceId,on,now,viewerId);
      if(before.on!==on)this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(deviceId,now,JSON.stringify({deviceName:this.deviceName(deviceId),kind:'away_changed',on,by:'viewer'}));
      this.db.exec('COMMIT');return after;
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** Pending approvals from the device's latest heartbeat: unexpired and not yet decided. */
  pendingApprovals(deviceId,now){
    const row=this.db.prepare('SELECT heartbeat FROM devices WHERE device_id=?').get(deviceId);
    if(!row)return [];
    const v=parseHeartbeat(JSON.parse(row.heartbeat));
    const decided=this.db.prepare('SELECT 1 FROM approval_decisions WHERE approval_id=?');
    return (v.approvals??[]).filter(a=>a.expiresAt>now&&!decided.get(a.approvalId));
  }
  /** One decision per approval, only for an approval the device itself reported. */
  decide({deviceId,approvalId,behavior,answers,remember},viewerId,now){
    this.db.exec('BEGIN IMMEDIATE');
    try{
      if(this.db.prepare('SELECT 1 FROM approval_decisions WHERE approval_id=?').get(approvalId)){this.db.exec('ROLLBACK');return 'already_decided';}
      const approval=this.pendingApprovals(deviceId,now).find(a=>a.approvalId===approvalId);
      if(!approval){this.db.exec('ROLLBACK');return 'approval_unavailable';}
      // Questions need answers that match them exactly; plain prompts take none.
      if(behavior==='allow'&&(approval.questions?!validAnswers(approval.questions,answers):answers!==undefined)){this.db.exec('ROLLBACK');return 'invalid_answers';}
      if(remember&&!(approval.remember??[]).some(o=>o.scope===remember)){this.db.exec('ROLLBACK');return 'invalid_answers';}
      this.db.prepare('INSERT INTO approval_decisions(approval_id,device_id,behavior,decided_by,decided_at,answers,remember) VALUES(?,?,?,?,?,?,?)').run(approvalId,deviceId,behavior,viewerId,now,behavior==='allow'&&answers?JSON.stringify(answers):null,behavior==='allow'&&remember?remember:null);
      // Audit without the summary: which tool, what answer, when.
      this.db.prepare('INSERT INTO activity(device_id,received_at,payload) VALUES(?,?,?)').run(deviceId,now,JSON.stringify({deviceName:this.deviceName(deviceId),kind:'approval_decided',behavior,tool:approval.tool,sessionKey:approval.sessionKey}));
      this.db.exec('COMMIT');return 'ok';
    }catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** Decisions for approvals still pending in this heartbeat (re-sent until the PC stops reporting them). */
  decisionsFor(heartbeat){
    const ids=(heartbeat.approvals??[]).map(a=>a.approvalId);
    if(!ids.length)return [];
    const get=this.db.prepare('SELECT behavior,answers,remember FROM approval_decisions WHERE approval_id=? AND device_id=?');
    return ids.flatMap(id=>{const r=get.get(id,heartbeat.deviceId);return r?[{approvalId:id,behavior:r.behavior,...(r.answers?{answers:JSON.parse(r.answers)}:{}),...(r.remember?{remember:r.remember}:{})}]:[];});
  }
  activity(allowed,now,viewerId=null){
    const seen=new Map();const visible=id=>{if(!seen.has(id))seen.set(id,this.visibleTo(id,viewerId));return seen.get(id);};
    // Only this phone's PCs, chosen in SQL: other tenants' rows never crowd them out.
    const ids=[...allowed].filter(id=>visible(id));
    return this.db.prepare(`SELECT * FROM activity WHERE received_at>=? AND device_id IN (${inList(ids)}) ORDER BY id DESC LIMIT 100`).all(now-7*86400000,...ids).map(row=>({id:row.id,deviceId:row.device_id,receivedAt:row.received_at,...JSON.parse(row.payload)}));
  }
  /** Step 5 tenancy: a PC that requires signatures and names its phones is visible only to them. */
  visibleTo(deviceId,viewerId){
    if(!viewerId)return true;
    const row=this.db.prepare('SELECT heartbeat FROM devices WHERE device_id=?').get(deviceId);
    if(!row)return true;
    try{return visibleFor(JSON.parse(row.heartbeat),viewerId);}catch{return false;}
  }
  /** Everything readable the relay kept for a PC before it required signatures. */
  purgePlaintext(deviceId){
    for(const t of ['activity','approval_decisions','commands','diffs','transcripts'])this.db.prepare(`DELETE FROM ${t} WHERE device_id=?`).run(deviceId);
  }
  list(allowed,now,viewerId=null){
    const devices=[];
    for(const row of this.db.prepare('SELECT * FROM devices ORDER BY last_seen DESC,device_id').all()){
      if(!allowed.has(row.device_id))continue;
      const v=parseHeartbeat(JSON.parse(row.heartbeat));
      if(viewerId&&!visibleFor(v,viewerId))continue;
      const online=now>=row.last_seen&&now-row.last_seen<60000;
      devices.push({...v,quota:freshQuota(v.quota,{now,deviceOnline:online}),quotas:(v.quotas??(v.quota?[v.quota]:[])).map(q=>freshQuota(q,{now,deviceOnline:online})).filter(Boolean),lastSeen:row.last_seen,online,approvals:online?this.pendingApprovals(row.device_id,now):[],away:this.away(row.device_id),commandResults:undefined,remoteControl:online&&v.remoteControl===true,remoteDesktop:online&&v.remoteDesktop===true,workspaces:v.workspaces??[],managed:v.managed??[],commands:viewerId?this.recentCommands(row.device_id,viewerId,now):[],...(v.sessions===undefined?{}:{sessions:ageSessionSnapshot(v.sessions,{now,deviceOnline:online})})});
    }
    return devices;
  }
  prune(allowed,now){
    const rows=this.db.prepare('SELECT device_id,last_seen FROM devices').all();
    const remove=this.db.prepare('DELETE FROM devices WHERE device_id=?');
    this.db.exec('BEGIN IMMEDIATE');
    try{for(const row of rows)if(!allowed.has(row.device_id)||now-row.last_seen>30*86400000)remove.run(row.device_id);
      this.db.prepare('DELETE FROM desk_replies WHERE created_at<?').run(now-DESK_REPLY_TTL_MS);
      this.db.prepare('DELETE FROM activity WHERE received_at<?').run(now-7*86400000);
      const activityDevices=this.db.prepare('SELECT DISTINCT device_id FROM activity').all();
      for(const row of activityDevices)if(!allowed.has(row.device_id))this.db.prepare('DELETE FROM activity WHERE device_id=?').run(row.device_id);
      this.db.exec('COMMIT');}
    catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  close(){this.db.close();}
}
