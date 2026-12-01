use crate::contract::{Event,Snapshot,TTL,MAX_SESSIONS,MAX_RECEIPTS,sha};
use anyhow::{Result,ensure};
use rusqlite::{Connection,OptionalExtension,TransactionBehavior,params};
use serde::Serialize;
use std::{path::Path,time::Duration};
use uuid::Uuid;

#[derive(Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Receipt{pub status:&'static str,pub current_seq:i64}
fn receipt(status:&'static str,current_seq:i64)->Receipt{Receipt{status,current_seq}}
struct Prior{seq:i64,at:i64,generation:String,status:String,connected:bool,turn:Option<String>}
pub struct Store{db:Connection,generation:String}
/// Stable observed states (the agent finished, failed or is waiting for the user) stay valid for 12 h
/// while this agent generation is connected. Activity states need events: a running session with no
/// event for 10 min becomes unknown. Nothing is ever inferred as completed.
const STABLE_WINDOW:i64=12*3_600_000;
const ACTIVE_WINDOW:i64=10*60_000;
/// Stale (unknown) sessions are reported only while their last event is under 1 h old; older ones are
/// left out of the snapshot entirely so phones are not flooded with dead sessions.
const STALE_VISIBLE:i64=3_600_000;
fn freshness_window(status:&str)->i64{
    if matches!(status,"idle"|"waiting_approval"|"waiting_input"|"failed"|"interrupted"|"rate_limited"|"completed"){STABLE_WINDOW}else{ACTIVE_WINDOW}
}
impl Store{
    pub fn open(path:&Path)->Result<Self>{
        let db=Connection::open(path)?;
        db.busy_timeout(Duration::from_millis(300))?;
        let schema:i64=db.query_row("PRAGMA user_version",[],|r|r.get(0))?;
        ensure!((0..=3).contains(&schema),"unsupported native store schema");
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS native_states(
            session_key TEXT PRIMARY KEY, seq INTEGER NOT NULL, observed_at INTEGER NOT NULL,
            generation TEXT NOT NULL, status TEXT NOT NULL, connected INTEGER NOT NULL,
            provider TEXT NOT NULL, host TEXT NOT NULL, turn_hash TEXT
        );
        CREATE TABLE IF NOT EXISTS native_receipts(
            event_id TEXT PRIMARY KEY,digest TEXT NOT NULL,observed_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS native_receipts_age ON native_receipts(observed_at);")?;
        // v2: display metadata (folder name, latest tool name). Additive; older rows stay NULL.
        if schema<2{
            let has=|col:&str|db.prepare("SELECT 1 FROM pragma_table_info('native_states') WHERE name=?").and_then(|mut q|q.exists([col]));
            if !has("project")?{db.execute_batch("ALTER TABLE native_states ADD COLUMN project TEXT")?;}
            if !has("activity")?{db.execute_batch("ALTER TABLE native_states ADD COLUMN activity TEXT")?;}
            db.execute_batch("PRAGMA user_version=2")?;
        }
        // v3: last reply preview; local-only ids for continuing a session from the phone.
        if schema<3{
            let has=|col:&str|db.prepare("SELECT 1 FROM pragma_table_info('native_states') WHERE name=?").and_then(|mut q|q.exists([col]));
            if !has("last_reply")?{db.execute_batch("ALTER TABLE native_states ADD COLUMN last_reply TEXT")?;}
            db.execute_batch("PRAGMA user_version=3")?;
        }
        db.execute_batch("CREATE TABLE IF NOT EXISTS session_local(session_key TEXT PRIMARY KEY, provider TEXT NOT NULL,
            session_id TEXT, transcript_path TEXT, workdir TEXT, updated_at INTEGER NOT NULL);")?;
        Ok(Self{db,generation:Uuid::new_v4().to_string()})
    }
    /// Local ids of a session (claude session id, transcript file, folder). PC only.
    pub fn local(&self,session_key:&str)->Option<SessionLocal>{
        self.db.query_row("SELECT provider,session_id,transcript_path,workdir FROM session_local WHERE session_key=?1",[session_key],
            |r|Ok(SessionLocal{provider:r.get(0)?,session_id:r.get(1)?,transcript_path:r.get(2)?,workdir:r.get(3)?})).optional().ok().flatten()
    }
    pub fn ingest(&mut self,event:&Event,device:&str,now:i64)->Result<Receipt>{
        event.validate(now)?;
        let key=event.key(device)?;
        let digest=sha(&serde_json::to_vec(&(&key,event))?);
        let tx=self.db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute("DELETE FROM native_receipts WHERE observed_at<=?",[now-TTL])?;
        // Remove old inactive metadata; never infer that a task completed.
        tx.execute("DELETE FROM native_states WHERE observed_at<?",[now.saturating_sub(30*86_400_000)])?;
        let prior=tx.query_row("SELECT seq,observed_at,generation,status,connected,turn_hash FROM native_states WHERE session_key=?",[&key],|r|
            Ok(Prior{seq:r.get(0)?,at:r.get(1)?,generation:r.get(2)?,status:r.get(3)?,connected:r.get(4)?,turn:r.get(5)?})).optional()?;
        let seq=prior.as_ref().map_or(0,|p|p.seq);
        let old:Option<String>=tx.query_row("SELECT digest FROM native_receipts WHERE event_id=?",[&event.event_id],|r|r.get(0)).optional()?;
        if let Some(old)=old{
            tx.commit()?;
            return Ok(receipt(if old==digest{"duplicate"}else{"conflict"},seq));
        }
        if let Some(p)=&prior{
            let wrong_turn=event.native_turn_hash.as_ref().zip(p.turn.as_ref()).is_some_and(|(a,b)|a!=b);
            let late_tool=event.native_turn_hash.is_some()&&p.turn.is_some()&&event.kind=="tool_activity"&&matches!(p.status.as_str(),"idle"|"completed"|"failed"|"interrupted");
            if event.observed_at<p.at||(event.kind!="turn_started"&&(wrong_turn||late_tool)){
                tx.commit()?;return Ok(receipt("out_of_order",seq));
            }
        }else{
            // An end for a session never seen (Qwen Code sends one with a fresh id at exit) is not a session.
            if event.kind=="source_disconnected"{tx.commit()?;return Ok(receipt("ignored",seq));}
            let count:i64=tx.query_row("SELECT count(*) FROM native_states",[],|r|r.get(0))?;
            if count>=MAX_SESSIONS{
                // Evict only the oldest stale observation, never a fresh active record.
                let removed=tx.execute("DELETE FROM native_states WHERE session_key=(SELECT session_key FROM native_states WHERE observed_at<=? OR generation<>? OR connected=0 ORDER BY observed_at,session_key LIMIT 1)",params![now-TTL,self.generation])?;
                ensure!(removed==1,"session_limit");
            }
        }
        let count:i64=tx.query_row("SELECT count(*) FROM native_receipts",[],|r|r.get(0))?;
        ensure!(count<MAX_RECEIPTS,"receipt_limit");
        let attached=prior.as_ref().is_some_and(|p|p.generation==self.generation&&p.connected);
        let old_status=prior.as_ref().map_or("unknown",|p|p.status.as_str());
        let (status,connected)=match event.kind.as_str(){
            "session_discovered"=>(if prior.is_none(){"discovered"}else if attached{old_status}else{"unknown"},true),
            "turn_started"|"tool_activity"=>("running",true),
            "turn_ended"=>("idle",true),
            "failed"=>("failed",true),"interrupted"=>("interrupted",true),"rate_limited"=>("rate_limited",true),
            "approval_requested"=>("waiting_approval",true),"input_requested"=>("waiting_input",true),
            // The agent closed in the middle of a turn (crash, killed, an error such as a disabled
            // model): the turn did not finish, so it is interrupted, not still running.
            "source_disconnected"=>(if !attached{"unknown"}else if matches!(old_status,"running"|"waiting_approval"|"waiting_input"){"interrupted"}else{old_status},false),
            _=>unreachable!(),
        };
        let turn=event.native_turn_hash.as_ref().or_else(||if event.kind=="turn_started"{None}else{prior.as_ref().and_then(|p|p.turn.as_ref())});
        let next=seq.checked_add(1).ok_or_else(||anyhow::anyhow!("sequence_limit"))?;
        let (old_project,old_activity):(Option<String>,Option<String>)=tx.query_row("SELECT project,activity FROM native_states WHERE session_key=?",[&key],|r|Ok((r.get(0)?,r.get(1)?))).optional()?.unwrap_or((None,None));
        let project=event.project.clone().or(old_project);
        // A new turn clears the previous tool; tool events set it; other events keep it.
        let activity=match event.kind.as_str(){"turn_started"=>None,"tool_activity"=>event.activity.clone().or(old_activity),_=>old_activity};
        tx.execute("INSERT INTO native_states(session_key,seq,observed_at,generation,status,connected,provider,host,turn_hash,project,activity) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session_key) DO UPDATE SET seq=excluded.seq,observed_at=excluded.observed_at,generation=excluded.generation,status=excluded.status,connected=excluded.connected,turn_hash=excluded.turn_hash,project=excluded.project,activity=excluded.activity",
            params![key,next,event.observed_at,self.generation,status,connected,event.provider,event.host,turn,project,activity])?;
        if let Some(reply)=&event.last_reply{tx.execute("UPDATE native_states SET last_reply=?2 WHERE session_key=?1",params![key,reply])?;}
        // Local-only ids (continue from the phone, chat on request); never part of the snapshot.
        if event.session_id.is_some()||event.transcript_path.is_some()||event.workdir.is_some(){
            tx.execute("INSERT INTO session_local(session_key,provider,session_id,transcript_path,workdir,updated_at) VALUES(?1,?2,?3,?4,?5,?6)
                ON CONFLICT(session_key) DO UPDATE SET session_id=coalesce(excluded.session_id,session_id),transcript_path=coalesce(excluded.transcript_path,transcript_path),
                workdir=coalesce(excluded.workdir,workdir),updated_at=excluded.updated_at",
                params![key,event.provider,event.session_id,event.transcript_path,event.workdir,now])?;
        }
        tx.execute("INSERT INTO native_receipts VALUES(?,?,?)",params![event.event_id,digest,event.observed_at])?;
        tx.commit()?;
        Ok(receipt("accepted",next))
    }
    pub fn counts(&self,now:i64)->Result<(i64,i64)>{
        let total=self.db.query_row("SELECT count(*) FROM native_states",[],|r|r.get(0))?;
        let fresh=self.db.query_row("SELECT count(*) FROM native_states WHERE generation=? AND connected=1 AND observed_at>? AND observed_at<=?",params![self.generation,now-TTL,now+30_000],|r|r.get(0))?;
        Ok((total,fresh))
    }
    pub fn snapshot(&self,now:i64)->Result<Vec<Snapshot>>{
        // Waiting first, then running, then the rest; most recent first. Freshness is decided per row below.
        let mut stmt=self.db.prepare("SELECT session_key,seq,status,observed_at,provider,host,generation,connected,project,activity,last_reply FROM native_states WHERE observed_at>?1 AND NOT (connected=0 AND (status NOT IN ('idle','completed','failed','interrupted') OR observed_at<=?3)) AND (observed_at>?3 OR (generation=?2 AND connected=1 AND status IN ('idle','waiting_approval','waiting_input','failed','interrupted','rate_limited','completed'))) ORDER BY CASE WHEN generation=?2 AND connected=1 THEN CASE status WHEN 'waiting_approval' THEN 0 WHEN 'waiting_input' THEN 0 WHEN 'running' THEN 1 ELSE 2 END ELSE 3 END,observed_at DESC,session_key LIMIT 24")?;
        let rows=stmt.query_map(params![now.saturating_sub(STABLE_WINDOW),self.generation,now.saturating_sub(STALE_VISIBLE)],|r|{
            let at:i64=r.get(3)?;
            let generation:String=r.get(6)?;
            let connected:bool=r.get(7)?;
            let last:String=r.get(2)?;
            // A session closed after its turn finished (headless `claude -p`, a closed terminal) keeps
            // its last state and reply for an hour, so the phone can still read and continue it.
            let ended=!connected&&matches!(last.as_str(),"idle"|"completed"|"failed"|"interrupted")&&now.saturating_sub(at)<STALE_VISIBLE;
            let fresh=ended||(generation==self.generation&&connected&&at<=now+30_000&&now.saturating_sub(at)<freshness_window(&last));
            let waiting=fresh&&last.starts_with("waiting_");
            let cut_off=!connected&&last=="interrupted";
            Ok(Snapshot{session_key:r.get(0)?,seq:r.get(1)?,status:if fresh{last.clone()}else{"unknown".into()},last_known_status:last,freshness:if fresh{"observed"}else{"stale"},last_observed_at:at,source:"official_hook",pending_count:u8::from(waiting),provider:r.get(4)?,host:r.get(5)?,project:r.get(8)?,activity:r.get(9)?,last_reply:r.get(10)?,can_continue:false,cut_off})
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }
}
/// Local-only identifiers of a monitored session.
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct SessionLocal{pub provider:String,pub session_id:Option<String>,pub transcript_path:Option<String>,pub workdir:Option<String>}
