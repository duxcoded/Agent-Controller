//! Task queue (M5/FR-07): prompts from the phone run one after another per allowed folder, in one
//! continuing Claude Code session. Stored on this PC (SQLite) so it survives agent restarts.
//!
//! Rules (decided with the user): a failed or stopped task pauses its folder's queue; a task cut
//! off by an agent restart is marked interrupted and the queue pauses (never re-run blindly); a
//! rate-limited task goes back to the head of the queue and the queue resumes at the reset time.
use anyhow::{Result,ensure};
use rusqlite::{Connection,OptionalExtension,params};
use serde::Serialize;
use std::{path::Path,time::Duration};

pub const MAX_WAITING:i64=20;
pub const KEEP_FINISHED_MS:i64=3_600_000;
pub const PREVIEW:usize=200;

#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Task{pub task_id:String,pub position:i64,pub state:String,pub preview:String,pub created_at:i64,pub updated_at:i64}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct QueueView{pub workspace_id:String,pub paused:bool,pub reason:Option<String>,pub resume_at:Option<i64>,pub tasks:Vec<Task>}
/// Next task to run: id, prompt and the folder's continuing Claude session (if any).
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct Next{pub task_id:String,pub prompt:String,pub session:Option<String>}

pub struct Queue{db:Connection}
fn preview(prompt:&str)->String{
    let one=prompt.split_whitespace().collect::<Vec<_>>().join(" ");
    let red=pygg_sync_hook::redact(&one);
    let mut out=String::new();
    for c in red.chars(){if out.encode_utf16().count()+c.len_utf16()>PREVIEW-1{out.push('…');break;}out.push(c);}
    out
}
impl Queue{
    pub fn open(path:&Path,now:i64)->Result<Self>{
        let db=Connection::open(path)?;
        db.busy_timeout(Duration::from_millis(300))?;
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS tasks(task_id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL, position INTEGER NOT NULL,
            prompt TEXT, state TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS tasks_ws ON tasks(workspace_id,state,position);
        CREATE TABLE IF NOT EXISTS queues(workspace_id TEXT PRIMARY KEY, session TEXT, paused INTEGER NOT NULL DEFAULT 0,
            reason TEXT, resume_at INTEGER);")?;
        let q=Queue{db};
        // A task that was running when the agent stopped did not finish: never re-run it blindly.
        let cut:Vec<String>=q.db.prepare("SELECT DISTINCT workspace_id FROM tasks WHERE state='running'")?.query_map([],|r|r.get(0))?.collect::<Result<_,_>>()?;
        q.db.execute("UPDATE tasks SET state='interrupted',updated_at=?1 WHERE state='running'",[now])?;
        for ws in cut{q.pause(&ws,"agent_restarted",None)?;}
        Ok(q)
    }
    fn ensure_queue(&self,ws:&str)->Result<()>{self.db.execute("INSERT OR IGNORE INTO queues(workspace_id) VALUES(?1)",[ws])?;Ok(())}
    pub fn enqueue(&mut self,ws:&str,task_id:&str,prompt:&str,now:i64)->Result<(),&'static str>{
        let waiting:i64=self.db.query_row("SELECT count(*) FROM tasks WHERE workspace_id=?1 AND state='queued'",[ws],|r|r.get(0)).map_err(|_|"failed")?;
        if waiting>=MAX_WAITING{return Err("limit");}
        let last:i64=self.db.query_row("SELECT coalesce(max(position),-1) FROM tasks WHERE workspace_id=?1 AND state='queued'",[ws],|r|r.get(0)).map_err(|_|"failed")?;
        self.ensure_queue(ws).map_err(|_|"failed")?;
        self.db.execute("INSERT INTO tasks VALUES(?1,?2,?3,?4,'queued',?5,?5)",params![task_id,ws,last+1,prompt,now]).map_err(|_|"failed")?;
        Ok(())
    }
    /// Only waiting tasks can be cancelled.
    pub fn cancel(&mut self,task_id:&str,now:i64)->Result<(),&'static str>{
        let n=self.db.execute("UPDATE tasks SET state='cancelled',updated_at=?2 WHERE task_id=?1 AND state='queued'",params![task_id,now]).map_err(|_|"failed")?;
        if n==1{Ok(())}else{Err("unknown_task")}
    }
    /// Move a waiting task to `position` (0-based among waiting tasks of its folder).
    pub fn move_to(&mut self,task_id:&str,position:usize,now:i64)->Result<(),&'static str>{
        let ws:String=self.db.query_row("SELECT workspace_id FROM tasks WHERE task_id=?1 AND state='queued'",[task_id],|r|r.get(0)).optional().map_err(|_|"failed")?.ok_or("unknown_task")?;
        let mut ids:Vec<String>=self.db.prepare("SELECT task_id FROM tasks WHERE workspace_id=?1 AND state='queued' ORDER BY position").map_err(|_|"failed")?
            .query_map([&ws],|r|r.get(0)).map_err(|_|"failed")?.collect::<Result<_,_>>().map_err(|_|"failed")?;
        ids.retain(|i|i!=task_id);
        ids.insert(position.min(ids.len()),task_id.to_string());
        for (i,id) in ids.iter().enumerate(){self.db.execute("UPDATE tasks SET position=?2,updated_at=?3 WHERE task_id=?1",params![id,i as i64,now]).map_err(|_|"failed")?;}
        Ok(())
    }
    pub fn pause(&self,ws:&str,reason:&str,resume_at:Option<i64>)->Result<()>{
        self.ensure_queue(ws)?;
        self.db.execute("UPDATE queues SET paused=1,reason=?2,resume_at=?3 WHERE workspace_id=?1",params![ws,reason,resume_at])?;Ok(())
    }
    pub fn resume(&self,ws:&str)->Result<()>{
        self.ensure_queue(ws)?;
        self.db.execute("UPDATE queues SET paused=0,reason=NULL,resume_at=NULL WHERE workspace_id=?1",[ws])?;Ok(())
    }
    pub fn set_session(&self,ws:&str,session:&str)->Result<()>{
        self.ensure_queue(ws)?;self.db.execute("UPDATE queues SET session=?2 WHERE workspace_id=?1",params![ws,session])?;Ok(())
    }
    /// Take the next waiting task for a folder that is not paused (a passed resume time unpauses).
    pub fn take_next(&mut self,ws:&str,now:i64)->Result<Option<Next>>{
        let row:Option<(i64,Option<i64>,Option<String>)>=self.db.query_row("SELECT paused,resume_at,session FROM queues WHERE workspace_id=?1",[ws],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let Some((paused,resume_at,session))=row else{return Ok(None)};
        if paused==1{
            match resume_at{Some(t) if t<=now=>self.resume(ws)?,_=>return Ok(None)}
        }
        if self.db.query_row("SELECT count(*) FROM tasks WHERE workspace_id=?1 AND state='running'",[ws],|r|r.get::<_,i64>(0))?>0{return Ok(None);}
        let next:Option<(String,String)>=self.db.query_row("SELECT task_id,prompt FROM tasks WHERE workspace_id=?1 AND state='queued' ORDER BY position LIMIT 1",[ws],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        let Some((task_id,prompt))=next else{return Ok(None)};
        self.db.execute("UPDATE tasks SET state='running',updated_at=?2 WHERE task_id=?1",params![task_id,now])?;
        Ok(Some(Next{task_id,prompt,session}))
    }
    /// End of a task's turn. `outcome`: done | failed | interrupted | rate_limited.
    pub fn finish(&mut self,task_id:&str,outcome:&str,resume_at:Option<i64>,now:i64)->Result<()>{
        ensure!(matches!(outcome,"done"|"failed"|"interrupted"|"rate_limited"),"unknown outcome");
        let ws:Option<String>=self.db.query_row("SELECT workspace_id FROM tasks WHERE task_id=?1",[task_id],|r|r.get(0)).optional()?;
        let Some(ws)=ws else{return Ok(())};
        match outcome{
            "done"=>{self.db.execute("UPDATE tasks SET state='done',updated_at=?2 WHERE task_id=?1",params![task_id,now])?;}
            "rate_limited"=>{
                // Back to the head of the queue; resume at the reset time, or wait for the user.
                self.db.execute("UPDATE tasks SET state='queued',position=-1,updated_at=?2 WHERE task_id=?1",params![task_id,now])?;
                self.pause(&ws,"rate_limited",resume_at)?;
            }
            other=>{
                self.db.execute("UPDATE tasks SET state=?3,updated_at=?2 WHERE task_id=?1",params![task_id,now,other])?;
                self.pause(&ws,other,None)?;
            }
        }
        Ok(())
    }
    pub fn workspaces(&self)->Result<Vec<String>>{
        Ok(self.db.prepare("SELECT workspace_id FROM queues")?.query_map([],|r|r.get(0))?.collect::<Result<_,_>>()?)
    }
    pub fn has_task(&self,task_id:&str)->bool{
        self.db.query_row("SELECT 1 FROM tasks WHERE task_id=?1",[task_id],|_|Ok(())).optional().ok().flatten().is_some()
    }
    /// For the heartbeat: waiting/running tasks plus recently finished ones (≤20 per folder).
    pub fn views(&mut self,now:i64)->Result<Vec<QueueView>>{
        self.db.execute("DELETE FROM tasks WHERE state IN ('done','cancelled','failed','interrupted') AND updated_at<?1",[now-KEEP_FINISHED_MS])?;
        let mut out=vec![];
        for (ws,paused,reason,resume_at) in self.db.prepare("SELECT workspace_id,paused,reason,resume_at FROM queues ORDER BY workspace_id")?
            .query_map([],|r|Ok((r.get::<_,String>(0)?,r.get::<_,i64>(1)?,r.get::<_,Option<String>>(2)?,r.get::<_,Option<i64>>(3)?)))?.collect::<Result<Vec<_>,_>>()?{
            let tasks:Vec<Task>=self.db.prepare("SELECT task_id,position,state,prompt,created_at,updated_at FROM tasks WHERE workspace_id=?1
                ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END, CASE WHEN state='queued' THEN position ELSE -updated_at END LIMIT 20")?
                .query_map([&ws],|r|Ok(Task{task_id:r.get(0)?,position:r.get(1)?,state:r.get(2)?,preview:r.get::<_,Option<String>>(3)?.map(|p|preview(&p)).unwrap_or_default(),created_at:r.get(4)?,updated_at:r.get(5)?}))?
                .collect::<Result<_,_>>()?;
            if tasks.is_empty()&&paused==0{continue;}
            out.push(QueueView{workspace_id:ws,paused:paused==1,reason,resume_at,tasks});
        }
        Ok(out)
    }
}
/// Rate-limit text in a Claude Code result ("usage limit", "rate limit", "limit reached").
pub fn is_rate_limited(text:&str)->bool{
    let t=text.to_ascii_lowercase();
    t.contains("usage limit")||t.contains("rate limit")||t.contains("limit reached")||t.contains("rate_limit")
}
/// Reset time (ms) from a result like "Claude AI usage limit reached|1795600000", if present.
pub fn reset_from_text(text:&str)->Option<i64>{
    let (_,tail)=text.rsplit_once('|')?;
    let secs:i64=tail.trim().parse().ok()?;
    (1_600_000_000..=4_102_444_800).contains(&secs).then_some(secs*1000)
}
