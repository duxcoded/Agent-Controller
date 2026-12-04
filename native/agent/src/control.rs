//! Remote control (FR-03): run Claude Code headless ("managed" sessions) in folders the user
//! allowed on this PC, on commands from the paired phone.
//!
//! Safety model (ADR 0004):
//! - Off by default; switched on and given folders only on this PC (`~/.pygg-sync/control.json`).
//! - The relay sends ids and prompt text only. Paths, CLI flags and shell commands never come from it.
//! - Claude runs in its default permission mode with the user's own rules; prompts that need a
//!   decision go to the phone (approvals.rs). No skip-permissions flags.
//! - Each command runs at most once and only before it expires; bounded sessions, turns and output.
use anyhow::{Context,Result,ensure};
use serde::{Deserialize,Serialize};
use std::{collections::{HashMap,HashSet},path::{Path,PathBuf},process::Stdio,sync::{Arc,Mutex},time::Duration};
use tokio::{io::{AsyncBufReadExt,AsyncReadExt,BufReader},sync::oneshot};

pub const MAX_MANAGED:usize=4;
pub const MAX_WORKSPACES:usize=20;
pub const MAX_LAST_MESSAGE:usize=3000;
pub const MAX_PROMPT:usize=4000;
pub const TURN_LIMIT:Duration=Duration::from_secs(2*3600);
const SEEN_MS:i64=3_600_000;
const MAX_LINE:usize=1024*1024;

// ---------------------------------------------------------------- configuration on this PC
#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
pub struct Workspace{pub id:String,pub name:String,pub path:PathBuf}
#[derive(Clone,Debug,Default,Serialize,Deserialize)]
pub struct Config{#[serde(default)]pub enabled:bool,#[serde(default)]pub workspaces:Vec<Workspace>,
    /// Let the phone continue any monitored Claude Code session, not only those in `workspaces`.
    #[serde(default)]pub continue_any:bool}

fn config_path(dir:&Path)->PathBuf{dir.join("control.json")}
/// Missing or unreadable configuration means "off".
pub fn load(dir:&Path)->Config{
    std::fs::read(config_path(dir)).ok().and_then(|b|serde_json::from_slice::<Config>(&b).ok())
        .map(|mut c|{c.workspaces.retain(|w|valid_id(&w.id)&&w.path.is_absolute());c.workspaces.truncate(MAX_WORKSPACES);c}).unwrap_or_default()
}
pub fn save(dir:&Path,config:&Config)->Result<()>{
    let tmp=config_path(dir).with_extension("json.tmp");
    std::fs::write(&tmp,serde_json::to_vec_pretty(config)?)?;
    std::fs::rename(&tmp,config_path(dir))?;Ok(())
}
fn valid_id(id:&str)->bool{!id.is_empty()&&id.len()<=64&&id.bytes().all(|b|b.is_ascii_lowercase()||b.is_ascii_digit()||b==b'-')}
fn display_name(name:&str)->String{
    let clean:String=name.chars().filter(|c|!c.is_control()).collect();
    let mut out=String::new();
    for c in clean.trim().chars(){if out.encode_utf16().count()+c.len_utf16()>64{break;}out.push(c);}
    if out.is_empty(){"Project".into()}else{out}
}
pub fn set_enabled(dir:&Path,on:bool)->Result<Config>{let mut c=load(dir);c.enabled=on;save(dir,&c)?;Ok(c)}
pub fn set_continue_any(dir:&Path,on:bool)->Result<Config>{let mut c=load(dir);c.continue_any=on;save(dir,&c)?;Ok(c)}
pub fn add_workspace(dir:&Path,path:&Path,name:Option<&str>)->Result<Workspace>{
    let path=std::fs::canonicalize(path).context("folder not found")?;
    let path=PathBuf::from(plain(&path.to_string_lossy()));
    ensure!(path.is_dir(),"not a folder");
    let mut c=load(dir);
    ensure!(c.workspaces.len()<MAX_WORKSPACES,"at most {MAX_WORKSPACES} folders");
    if let Some(w)=c.workspaces.iter().find(|w|w.path==path){return Ok(w.clone());}
    let fallback=path.file_name().map(|n|n.to_string_lossy().to_string()).unwrap_or_default();
    let id=format!("ws-{}",&uuid::Uuid::new_v4().simple().to_string()[..12]);
    let w=Workspace{id,name:display_name(name.unwrap_or(&fallback)),path};
    c.workspaces.push(w.clone());save(dir,&c)?;Ok(w)
}
pub fn remove_workspace(dir:&Path,id:&str)->Result<bool>{
    let mut c=load(dir);let before=c.workspaces.len();
    c.workspaces.retain(|w|w.id!=id);save(dir,&c)?;Ok(c.workspaces.len()!=before)
}
fn plain(p:&str)->String{p.strip_prefix(r"\\?\").unwrap_or(p).to_string()}

/// Whether the phone may send the next prompt to a monitored session (FR-03 for open sessions).
/// Claude Code only; the session must be finished with its turn and have its id and folder
/// recorded on this PC; Remote control must be on; the folder allowed, or "continue any" on.
pub fn can_continue(config:&Config,local:&crate::store::SessionLocal,status:&str)->bool{
    if !config.enabled||!RUN_AGENTS.contains(&local.provider.as_str())||!matches!(status,"idle"|"completed"|"interrupted"|"failed"){return false;}
    let (Some(_),Some(dir))=(&local.session_id,&local.workdir)else{return false};
    config.continue_any||allowed_folder(config,Path::new(dir)).is_some()
}
/// The allowed workspace that contains `dir`, if any.
pub fn allowed_folder<'a>(config:&'a Config,dir:&Path)->Option<&'a Workspace>{
    let norm=|p:&Path|{let s=p.to_string_lossy().replace('/',"\\").trim_end_matches('\\').to_string();if cfg!(windows){s.to_lowercase()}else{s}};
    // Allowed folders are stored resolved (add_workspace), so resolve `dir` the same way: a session
    // reported through a symlink (macOS /var is /private/var) or a Windows short name (RUNNER~1)
    // is the same folder. A folder that no longer exists is compared as given.
    let real=std::fs::canonicalize(dir).ok().map(|p|PathBuf::from(plain(&p.to_string_lossy())));
    let d=norm(real.as_deref().unwrap_or(dir));
    config.workspaces.iter().find(|w|{let r=norm(&w.path);d==r||d.starts_with(&format!("{r}\\"))})
}
/// Claude Code CLI on this PC (PATH or the native installer's ~/.local/bin). Windows: .exe only,
/// so no shell is involved in passing the prompt.
pub fn find_claude()->Option<PathBuf>{
    if let Some(p)=std::env::var_os("PYGG_SYNC_CLAUDE").map(PathBuf::from){return p.is_file().then_some(p);}
    let mut paths=std::env::var_os("PATH").map(|s|std::env::split_paths(&s).collect::<Vec<_>>()).unwrap_or_default();
    if let Some(h)=dirs::home_dir(){paths.push(h.join(".local").join("bin"));}
    let name=if cfg!(windows){"claude.exe"}else{"claude"};
    paths.into_iter().filter(|p|p.is_absolute()).map(|p|p.join(name)).find(|p|p.is_file())
}

// ---------------------------------------------------------------- wire types
#[derive(Clone,Debug,Deserialize)]
#[serde(rename_all="camelCase")]
pub struct Command{pub command_id:String,#[serde(rename="type")]pub kind:String,#[serde(default)]pub workspace_id:Option<String>,
    #[serde(default)]pub task_id:Option<String>,#[serde(default)]pub position:Option<usize>,
    #[serde(default)]pub project_id:Option<String>,#[serde(default)]pub file:Option<String>,
    #[serde(default)]pub session_key:Option<String>,
    #[serde(default)]pub managed_id:Option<String>,#[serde(default)]pub prompt:Option<String>,pub expires_at:i64,
    /// `start`: which agent runs it (RUN_AGENTS); Claude Code when absent.
    #[serde(default)]pub agent:Option<String>}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct CommandResult{pub command_id:String,pub ok:bool,
    #[serde(skip_serializing_if="Option::is_none")]pub error:Option<&'static str>,
    #[serde(skip_serializing_if="Option::is_none")]pub managed_id:Option<String>}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct WorkspaceInfo{pub id:String,pub name:String}
#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Managed{pub managed_id:String,pub workspace_id:String,pub session_key:Option<String>,pub status:String,
    pub activity:Option<String>,pub last_message:String,pub started_at:i64,pub updated_at:i64,
    /// Which agent runs this session; omitted for Claude Code.
    #[serde(default="claude_code",skip_serializing_if="is_claude_code")]pub agent:String}
fn claude_code()->String{"claude-code".into()}
fn is_claude_code(a:&String)->bool{a=="claude-code"}
/// Agents a phone can start or continue: each needs a headless mode with machine-readable output.
pub const RUN_AGENTS:&[&str]=&["claude-code","codex"];
/// The agents this PC can run now (their program is installed).
pub fn run_agents(claude:Option<&Path>)->Vec<String>{
    RUN_AGENTS.iter().filter(|a|match **a{"claude-code"=>claude.is_some(),"codex"=>crate::quota::find_codex().is_some(),_=>false}).map(|a|a.to_string()).collect()
}

// ---------------------------------------------------------------- stream-json parsing
/// What one line of `claude -p --output-format stream-json` tells us.
#[derive(Debug,PartialEq,Eq)]
pub enum Line{Init(String),Tool(String),Text(String),Result{text:String,error:bool},RateLimit,Other}
pub fn parse_line(line:&str)->Line{
    let Ok(v)=serde_json::from_str::<serde_json::Value>(line)else{return Line::Other};
    match v["type"].as_str(){
        // Retries because of the usage limit: the turn will end rate-limited.
        Some("system") if v["subtype"]=="api_retry"&&v["error"]=="rate_limit"=>Line::RateLimit,
        Some("system") if v["subtype"]=="init"=>v["session_id"].as_str().filter(|s|!s.is_empty()&&s.len()<=128).map(|s|Line::Init(s.into())).unwrap_or(Line::Other),
        Some("assistant")=>{
            let content=v["message"]["content"].as_array().cloned().unwrap_or_default();
            if let Some(t)=content.iter().rev().find(|c|c["type"]=="tool_use").and_then(|c|c["name"].as_str()).and_then(pygg_sync_hook::tool_name){return Line::Tool(t);}
            let text:Vec<&str>=content.iter().filter(|c|c["type"]=="text").filter_map(|c|c["text"].as_str()).collect();
            if text.is_empty(){Line::Other}else{Line::Text(text.join("\n"))}
        }
        Some("result")=>Line::Result{text:v["result"].as_str().unwrap_or("").into(),error:v["is_error"].as_bool().unwrap_or(false)||v["subtype"].as_str().is_some_and(|s|s!="success")},
        _=>Line::Other,
    }
}
/// One line of `codex exec --json`.
pub fn parse_codex_line(line:&str)->Line{
    let Ok(v)=serde_json::from_str::<serde_json::Value>(line)else{return Line::Other};
    match v["type"].as_str(){
        Some("thread.started")=>v["thread_id"].as_str().filter(|s|!s.is_empty()&&s.len()<=128).map(|s|Line::Init(s.into())).unwrap_or(Line::Other),
        Some("item.started")|Some("item.completed")=>match v["item"]["type"].as_str(){
            Some("agent_message") if v["type"]=="item.completed"=>v["item"]["text"].as_str().filter(|t|!t.is_empty()).map(|t|Line::Text(t.into())).unwrap_or(Line::Other),
            Some("command_execution")=>Line::Tool("Bash".into()),
            Some("file_change")=>Line::Tool("Edit".into()),
            Some("web_search")=>Line::Tool("WebSearch".into()),
            Some("mcp_tool_call")=>v["item"]["server"].as_str().and_then(|s|pygg_sync_hook::tool_name(&format!("mcp__{s}__x"))).map(Line::Tool).unwrap_or(Line::Other),
            _=>Line::Other,
        },
        Some("turn.completed")=>Line::Result{text:String::new(),error:false},
        Some("turn.failed")|Some("error")=>{
            let msg=v["error"]["message"].as_str().or_else(||v["message"].as_str()).unwrap_or("Codex stopped with an error.");
            if msg.to_ascii_lowercase().contains("rate limit")||msg.contains("usage limit"){Line::RateLimit}else{Line::Result{text:msg.into(),error:true}}
        }
        _=>Line::Other,
    }
}
/// Claude's reply for the phone: redacted line by line, at most MAX_LAST_MESSAGE UTF-16 units.
pub fn phone_text(text:&str)->String{
    let redacted:Vec<String>=text.lines().map(pygg_sync_hook::redact).collect();
    let joined=redacted.join("\n");
    let mut out=String::new();
    for c in joined.chars(){
        let c=if c.is_control()&&c!='\n'&&c!='\t'{' '}else{c};
        if out.encode_utf16().count()+c.len_utf16()>MAX_LAST_MESSAGE-1{out.push('…');break;}
        out.push(c);
    }
    out
}
/// Same session key the hook events of this session get (contract.rs Event::key, host "terminal").
pub fn session_key(device:&str,session_id:&str)->String{session_key_for(device,"claude-code",session_id)}
pub fn session_key_for(device:&str,agent:&str,session_id:&str)->String{
    let native=crate::contract::sha(session_id.as_bytes());
    crate::contract::sha(&serde_json::to_vec(&[device,"local",agent,"terminal",native.as_str()]).unwrap_or_default())
}

// ---------------------------------------------------------------- runner
struct Entry{info:Managed,claude_session:Option<String>,cwd:PathBuf,stop:Option<oneshot::Sender<&'static str>>,
    /// Loaded at start as a run the previous agent left running (see with_store).
    cut_off:bool,
    /// Queue task this turn runs (task queue, M5).
    task:Option<String>}
#[derive(Default)]
struct State{managed:HashMap<String,Entry>,seen:HashMap<String,i64>,results:Vec<CommandResult>,native_hashes:HashSet<String>,
    /// The managed session that runs each folder's queue.
    queue_sessions:HashMap<String,String>}

#[derive(Clone)]
pub struct Runner{dir:PathBuf,device:String,claude:Option<PathBuf>,state:Arc<Mutex<State>>,store:Option<Arc<Mutex<crate::store::Store>>>,
    queue:Option<Arc<Mutex<crate::queue::Queue>>>,quota:Option<Arc<Mutex<HashMap<String,crate::quota::Quota>>>>}
impl Runner{
    pub fn new(dir:PathBuf,device:String,claude:Option<PathBuf>)->Self{
        let state=State{managed:load_managed(&dir,crate::contract::now_ms()),..Default::default()};
        let state=State{native_hashes:state.managed.values().filter_map(|e|e.claude_session.as_ref()).map(|c|crate::contract::sha(c.as_bytes())).collect(),..state};
        Runner{dir,device,claude,state:Arc::new(Mutex::new(state)),store:None,queue:None,quota:None}
    }
    /// Keep the managed list on disk so "Started from this phone" survives an agent restart.
    fn save(&self){if let Ok(s)=self.state.lock(){save_managed(&self.dir,&s.managed);}}
    /// Persistent task queue (M5) and the latest usage samples (for rate-limit reset times).
    pub fn with_queue(mut self,queue:Arc<Mutex<crate::queue::Queue>>)->Self{self.queue=Some(queue);self}
    pub fn with_quota(mut self,quota:Arc<Mutex<HashMap<String,crate::quota::Quota>>>)->Self{self.quota=Some(quota);self}
    /// Queues for the heartbeat (folders still allowed only).
    pub fn queues(&self,now:i64)->Vec<crate::queue::QueueView>{
        let allowed:HashSet<String>=self.config().workspaces.into_iter().map(|w|w.id).collect();
        self.queue.as_ref().and_then(|q|q.lock().ok()?.views(now).ok()).unwrap_or_default().into_iter().filter(|v|allowed.contains(&v.workspace_id)).collect()
    }
    /// When a rate-limited queue may resume: the reset of a full window, else the 5-hour reset.
    fn reset_time(&self)->Option<i64>{
        let q=self.quota.as_ref()?.lock().ok()?.get("claude-code")?.clone();
        let full=q.windows.iter().filter(|w|w.used_percent>=100).filter_map(|w|w.resets_at).max();
        full.or_else(||q.windows.iter().find(|w|w.slot=="five_hour").and_then(|w|w.resets_at)).map(|s|s*1000)
    }
    /// Start the next queued task in every allowed folder whose queue is idle (called every ~2 s).
    pub fn tick(&self,now:i64){
        let config=self.config();
        // Remote control turned off on the PC: nothing started from the phone keeps running.
        if !config.enabled{self.stop_with("Stopped: Remote control was turned off on the PC.");return;}
        let Some(queue)=&self.queue else{return};
        for ws in &config.workspaces{
            let existing=self.state.lock().ok().and_then(|s|s.queue_sessions.get(&ws.id).cloned());
            let busy=existing.as_ref().is_some_and(|id|self.state.lock().is_ok_and(|s|s.managed.get(id).is_some_and(|e|matches!(e.info.status.as_str(),"starting"|"running"))));
            if busy{continue;}
            // No free slot (every run is in progress): leave the task queued for a later tick.
            let has_entry=existing.as_ref().is_some_and(|id|self.state.lock().is_ok_and(|s|s.managed.contains_key(id)));
            if !has_entry&&self.state.lock().is_ok_and(|mut s|{make_room(&mut s);s.managed.len()>=MAX_MANAGED}){continue;}
            let Ok(Some(next))=queue.lock().map_err(|_|()).and_then(|mut q|q.take_next(&ws.id,now).map_err(|_|()))else{continue};
            let id=match existing.filter(|id|self.state.lock().is_ok_and(|s|s.managed.contains_key(id))){
                Some(id)=>id,
                None=>{
                    let id=uuid::Uuid::new_v4().to_string();
                    if let Ok(mut s)=self.state.lock(){
                        // Room for the queue's run within MAX_MANAGED (the relay's limit too).
                        make_room(&mut s);
                        s.managed.insert(id.clone(),Entry{info:Managed{managed_id:id.clone(),workspace_id:ws.id.clone(),session_key:next.session.as_ref().map(|c|session_key(&self.device,c)),status:"starting".into(),activity:None,last_message:String::new(),started_at:now,updated_at:now,agent:claude_code()},claude_session:next.session.clone(),cwd:ws.path.clone(),stop:None,task:None,cut_off:false});
                        s.queue_sessions.insert(ws.id.clone(),id.clone());
                    }
                    id
                }
            };
            let resume=self.state.lock().ok().and_then(|mut s|{let e=s.managed.get_mut(&id)?;e.task=Some(next.task_id.clone());e.info.status="starting".into();e.claude_session.clone()});
            if self.spawn_turn(&id,&next.prompt,resume).is_err(){
                if let Ok(mut q)=queue.lock(){let _=q.finish(&next.task_id,"failed",None,now);}
            }
        }
    }
    /// Record the end of each managed turn in the session store, so a stopped or crashed run does
    /// not stay "waiting for approval" / "running" in the monitored session list.
    pub fn with_store(mut self,store:Arc<Mutex<crate::store::Store>>)->Self{
        self.store=Some(store);
        // Runs cut off by an agent restart: their sessions are ended too, so the session list
        // matches the run (interrupted, can be continued) instead of "not confirmed".
        let cut:Vec<String>=self.state.lock().map(|s|s.managed.values().filter(|e|e.cut_off).map(|e|e.info.managed_id.clone()).collect()).unwrap_or_default();
        if !cut.is_empty(){for id in &cut{self.observe_end(id,"interrupted");}self.save();}
        self
    }
    fn observe_end(&self,id:&str,kind:&str){
        let (Some(store),Some((session,agent)))=(&self.store,self.state.lock().ok().and_then(|s|s.managed.get(id).and_then(|e|e.claude_session.clone().map(|c|(c,e.info.agent.clone())))))else{return};
        let now=crate::contract::now_ms();
        let event=|kind:&str,at:i64|crate::contract::Event{version:1,event_id:uuid::Uuid::new_v4().to_string(),provider:agent.clone(),host:"terminal".into(),
            native_session_hash:crate::contract::sha(session.as_bytes()),kind:kind.into(),observed_at:at,native_turn_hash:None,project:None,activity:None,workdir:None,check:None,session_id:None,transcript_path:None,last_reply:None};
        // The `claude -p` process has exited: the session is closed too, so an agent restart later
        // lists it as ended instead of "not confirmed".
        if let Ok(mut s)=store.lock(){let _=s.ingest(&event(kind,now),&self.device,now);let _=s.ingest(&event("source_disconnected",now+1),&self.device,now+1);}
    }
    pub fn config(&self)->Config{load(&self.dir)}
    /// A hook event from a session this runner started (by `nativeSessionHash`).
    pub fn is_managed(&self,native_session_hash:&str)->bool{
        self.state.lock().is_ok_and(|s|s.managed.values().any(|e|matches!(e.info.status.as_str(),"starting"|"running")&&e.claude_session.as_deref().is_some_and(|c|crate::contract::sha(c.as_bytes())==native_session_hash)))
    }
    pub fn running(&self)->bool{self.state.lock().is_ok_and(|s|s.managed.values().any(|e|matches!(e.info.status.as_str(),"starting"|"running")))}
    /// Snapshot for the heartbeat; `waiting` = session keys with a prompt waiting for the phone.
    pub fn managed(&self,waiting:&HashSet<String>)->Vec<Managed>{
        let Ok(s)=self.state.lock()else{return vec![]};
        let mut v:Vec<Managed>=s.managed.values().map(|e|{
            let mut m=e.info.clone();
            if m.status=="running"&&m.session_key.as_ref().is_some_and(|k|waiting.contains(k)){m.status="waiting_approval".into();}
            m
        }).collect();
        // Never more than the relay accepts, or every heartbeat would be refused: newest first.
        v.sort_by_key(|m|std::cmp::Reverse(m.updated_at));v.truncate(MAX_MANAGED);
        v.sort_by_key(|m|m.started_at);v
    }
    pub fn pending_results(&self)->Vec<CommandResult>{self.state.lock().map(|s|s.results.iter().take(16).cloned().collect()).unwrap_or_default()}
    pub fn ack_results(&self,sent:&[CommandResult]){
        if let Ok(mut s)=self.state.lock(){s.results.retain(|r|!sent.iter().any(|x|x.command_id==r.command_id));}
    }
    /// A command this PC could not open (e.g. expired): reported like a failed one.
    pub fn refuse(&self,command_id:&str,error:&'static str){
        if let Ok(mut s)=self.state.lock(){
            if s.results.iter().any(|r|r.command_id==command_id){return;}
            s.results.push(CommandResult{command_id:command_id.to_string(),ok:false,error:Some(error),managed_id:None});
        }
    }
    fn finish(&self,cmd:&Command,result:Result<Option<String>,&'static str>){
        if let Ok(mut s)=self.state.lock(){
            s.results.push(match result{
                Ok(managed_id)=>CommandResult{command_id:cmd.command_id.clone(),ok:true,error:None,managed_id},
                Err(e)=>CommandResult{command_id:cmd.command_id.clone(),ok:false,error:Some(e),managed_id:None},
            });
        }
    }
    /// Run one relay command at most once. Returns false when it was already seen.
    pub fn execute(&self,cmd:Command,now:i64)->bool{
        {
            let Ok(mut s)=self.state.lock()else{return false};
            s.seen.retain(|_,t|now-*t<SEEN_MS);
            if s.seen.contains_key(&cmd.command_id){return false;}
            s.seen.insert(cmd.command_id.clone(),now);
        }
        let result=self.run(&cmd,now);
        self.finish(&cmd,result);true
    }
    fn run(&self,cmd:&Command,now:i64)->Result<Option<String>,&'static str>{
        let config=self.config();
        if !config.enabled&&cmd.kind!="stop"{return Err("disabled");}
        if now>cmd.expires_at{return Err("expired");}
        match cmd.kind.as_str(){
            "start"=>{
                let ws=config.workspaces.iter().find(|w|Some(&w.id)==cmd.workspace_id.as_ref()).ok_or("unknown_workspace")?;
                let prompt=cmd.prompt.as_deref().filter(|p|valid_prompt(p)).ok_or("failed")?;
                let agent=cmd.agent.clone().unwrap_or_else(claude_code);
                if !run_agents(self.claude.as_deref()).contains(&agent){return Err("not_allowed");}
                let id=uuid::Uuid::new_v4().to_string();
                {
                    let mut s=self.state.lock().map_err(|_|"failed")?;
                    // Make room by forgetting the oldest finished sessions; never a running one.
                    make_room(&mut s);
                    if s.managed.len()>=MAX_MANAGED{return Err("limit");}
                    s.managed.insert(id.clone(),Entry{info:Managed{managed_id:id.clone(),workspace_id:ws.id.clone(),session_key:None,status:"starting".into(),activity:None,last_message:String::new(),started_at:now,updated_at:now,agent:agent.clone()},claude_session:None,cwd:ws.path.clone(),stop:None,task:None,cut_off:false});
                }
                self.spawn_turn(&id,prompt,None)?;Ok(Some(id))
            }
            "prompt"=>{
                let id=cmd.managed_id.clone().ok_or("unknown_session")?;
                let prompt=cmd.prompt.as_deref().filter(|p|valid_prompt(p)).ok_or("failed")?;
                let resume={
                    let mut s=self.state.lock().map_err(|_|"failed")?;
                    let e=s.managed.get_mut(&id).ok_or("unknown_session")?;
                    if matches!(e.info.status.as_str(),"starting"|"running"){return Err("busy");}
                    // The folder must still be allowed.
                    let allowed=allowed_folder(&config,&e.cwd).is_some()||(e.info.workspace_id=="ws-any"&&config.continue_any);
                    if !allowed{return Err("unknown_workspace");}
                    e.info.status="starting".into();e.info.activity=None;e.info.updated_at=now;
                    e.claude_session.clone()
                };
                self.spawn_turn(&id,prompt,resume)?;Ok(Some(id))
            }
            "stop"=>{
                let id=cmd.managed_id.clone().ok_or("unknown_session")?;
                let mut s=self.state.lock().map_err(|_|"failed")?;
                let e=s.managed.get_mut(&id).ok_or("unknown_session")?;
                if let Some(tx)=e.stop.take(){let _=tx.send("Stopped from the phone.");}
                Ok(Some(id))
            }
            "continue"=>{
                let key=cmd.session_key.as_deref().ok_or("unknown_session")?;
                let prompt=cmd.prompt.as_deref().filter(|p|valid_prompt(p)).ok_or("failed")?;
                let store=self.store.as_ref().ok_or("failed")?;
                let (local,status)={
                    let s=store.lock().map_err(|_|"failed")?;
                    let local=s.local(key).ok_or("unknown_session")?;
                    let status=s.snapshot(crate::contract::now_ms()).map_err(|_|"failed")?.into_iter().find(|r|r.session_key==key).map(|r|r.status).unwrap_or_default();
                    (local,status)
                };
                if !matches!(status.as_str(),"idle"|"completed"|"interrupted"|"failed"){return Err("busy");}
                if !can_continue(&config,&local,&status){return Err("not_allowed");}
                let (Some(session),Some(dir))=(local.session_id.clone(),local.workdir.clone())else{return Err("unknown_session")};
                let ws=allowed_folder(&config,Path::new(&dir)).map(|w|w.id.clone()).unwrap_or_else(||"ws-any".into());
                // One managed entry per continued session; reuse it for further prompts.
                let existing=self.state.lock().ok().and_then(|s|s.managed.values().find(|e|e.claude_session.as_deref()==Some(session.as_str())).map(|e|e.info.managed_id.clone()));
                let id=match existing{
                    Some(id)=>{
                        let mut s=self.state.lock().map_err(|_|"failed")?;
                        let e=s.managed.get_mut(&id).ok_or("failed")?;
                        if matches!(e.info.status.as_str(),"starting"|"running"){return Err("busy");}
                        e.info.status="starting".into();e.info.updated_at=now;id
                    }
                    None=>{
                        let id=uuid::Uuid::new_v4().to_string();
                        let mut s=self.state.lock().map_err(|_|"failed")?;
                        make_room(&mut s);
                        if s.managed.len()>=MAX_MANAGED{return Err("limit");}
                        s.native_hashes.insert(crate::contract::sha(session.as_bytes()));
                        s.managed.insert(id.clone(),Entry{info:Managed{managed_id:id.clone(),workspace_id:ws,session_key:Some(key.to_string()),status:"starting".into(),activity:None,last_message:String::new(),started_at:now,updated_at:now,agent:local.provider.clone()},claude_session:Some(session.clone()),cwd:std::path::PathBuf::from(&dir),stop:None,task:None,cut_off:false});
                        id
                    }
                };
                self.spawn_turn(&id,prompt,Some(session))?;
                Ok(Some(id))
            }
            "enqueue"=>{
                let ws=config.workspaces.iter().find(|w|Some(&w.id)==cmd.workspace_id.as_ref()).ok_or("unknown_workspace")?;
                let prompt=cmd.prompt.as_deref().filter(|p|valid_prompt(p)).ok_or("failed")?;
                let queue=self.queue.as_ref().ok_or("failed")?;
                let task=uuid::Uuid::new_v4().to_string();
                queue.lock().map_err(|_|"failed")?.enqueue(&ws.id,&task,prompt,now)?;
                Ok(None)
            }
            "cancel"|"move"=>{
                let task=cmd.task_id.as_deref().ok_or("unknown_task")?;
                let mut q=self.queue.as_ref().ok_or("failed")?.lock().map_err(|_|"failed")?;
                if cmd.kind=="cancel"{q.cancel(task,now)}else{q.move_to(task,cmd.position.ok_or("failed")?,now)}?;
                Ok(None)
            }
            "pause"|"resume"=>{
                let ws=config.workspaces.iter().find(|w|Some(&w.id)==cmd.workspace_id.as_ref()).ok_or("unknown_workspace")?;
                let q=self.queue.as_ref().ok_or("failed")?.lock().map_err(|_|"failed")?;
                if cmd.kind=="pause"{q.pause(&ws.id,"user",None)}else{q.resume(&ws.id)}.map_err(|_|"failed")?;
                Ok(None)
            }
            _=>Err("failed"),
        }
    }
    fn spawn_turn(&self,id:&str,prompt:&str,resume:Option<String>)->Result<(),&'static str>{
        let (cwd,agent)=self.state.lock().map_err(|_|"failed")?.managed.get(id).map(|e|(e.cwd.clone(),e.info.agent.clone())).ok_or("unknown_session")?;
        if agent=="codex"{return self.spawn_codex(id,prompt,resume,&cwd);}
        let claude=self.claude.clone().ok_or("failed")?;
        let mut command=tokio::process::Command::new(&claude);
        command.arg("-p").args(["--output-format","stream-json","--verbose","--permission-mode","default"]);
        if let Some(r)=&resume{command.arg("--resume").arg(r);}
        // Questions to the phone (headless Claude Code has no AskUserQuestion): our own MCP tool,
        // tied to this session by id. A new session gets its id up front.
        let session=resume.clone().unwrap_or_else(||uuid::Uuid::new_v4().to_string());
        if resume.is_none(){command.arg("--session-id").arg(&session);}
        if let Some(hook)=ask_server(){
            let config=serde_json::json!({"mcpServers":{"pygg":{"type":"stdio","command":hook,"args":["mcp-ask"],"env":{"PYGG_SYNC_ASK_SESSION":session}}}});
            command.arg("--mcp-config").arg(config.to_string()).args(["--allowedTools","mcp__pygg__ask_user"])
                .arg("--append-system-prompt").arg(ASK_PROMPT).env("MCP_TOOL_TIMEOUT","330000");
        }
        command.current_dir(&cwd).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
        // Use the same credentials the user's interactive Claude Code uses: in `-p` mode an
        // ANTHROPIC_API_KEY in the environment would win over the user's Claude login even when
        // the user never approved that key in Claude Code.
        if !use_env_api_key(){command.env_remove("ANTHROPIC_API_KEY");}
        // Last, after `--`: a prompt that starts with "-" is text, not an option.
        command.arg("--").arg(prompt);
        #[cfg(windows)]{command.creation_flags(0x08000000);} // CREATE_NO_WINDOW
        self.run_child(id,command,parse_line,"Claude Code")
    }
    /// Codex CLI: `codex exec --json`, continued with `codex exec resume <thread> …`. It may edit
    /// files in the allowed folder but has no network (sandbox `workspace-write`, as Codex's Auto).
    fn spawn_codex(&self,id:&str,prompt:&str,resume:Option<String>,cwd:&Path)->Result<(),&'static str>{
        let codex=crate::quota::find_codex().ok_or("failed")?;
        let mut command=tokio::process::Command::new(&codex);
        command.arg("exec");
        if resume.is_some(){command.arg("resume");}
        command.args(["--json","--skip-git-repo-check","-c","sandbox_mode=\"workspace-write\""]);
        if let Some(r)=&resume{command.arg(r);}
        command.arg("--").arg(prompt);
        command.current_dir(cwd).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
        for (key,_) in std::env::vars_os(){if key.to_string_lossy().starts_with("PYGG_SYNC_"){command.env_remove(key);}}
        #[cfg(windows)]{command.creation_flags(0x08000000);}
        self.run_child(id,command,parse_codex_line,"Codex")
    }
    fn run_child(&self,id:&str,mut command:tokio::process::Command,parse:fn(&str)->Line,name:&'static str)->Result<(),&'static str>{
        let mut child=match command.spawn(){Ok(c)=>c,Err(_)=>{self.update(id,|m|{m.status="failed".into();m.last_message=format!("{name} could not be started on the PC.");});return Err("failed");}};
        // Tie Claude (and everything it starts) to the agent's lifetime, even on a hard kill.
        bind_to_agent(&child);
        let (stop_tx,stop_rx)=oneshot::channel();
        if let Ok(mut s)=self.state.lock(){if let Some(e)=s.managed.get_mut(id){e.stop=Some(stop_tx);e.info.status="running".into();}}
        let runner=self.clone();let id=id.to_string();
        tokio::spawn(async move{
            let stdout=child.stdout.take();
            let reader=async{
                let Some(out)=stdout else{return None};
                let mut lines=BufReader::new(out);let mut buf=Vec::new();let mut result=None;let mut limited=false;
                loop{
                    buf.clear();
                    match (&mut lines).take(MAX_LINE as u64).read_until(b'\n',&mut buf).await{Ok(0)|Err(_)=>break,Ok(_)=>{}}
                    if buf.len()>=MAX_LINE{continue;}
                    match parse(&String::from_utf8_lossy(&buf)){
                        Line::Init(session)=>runner.on_init(&id,&session),
                        Line::Tool(t)=>runner.update(&id,|m|m.activity=Some(t)),
                        Line::Text(t)=>runner.update(&id,|m|m.last_message=phone_text(&t)),
                        Line::Result{text,error}=>result=Some((text,error)),
                        Line::RateLimit=>limited=true,
                        Line::Other=>{}
                    }
                }
                result.map(|(t,e):(String,bool)|(t,e,limited))
            };
            let mut why="Stopped after the 2-hour limit for one turn.";
            let outcome=tokio::select!{
                r=tokio::time::timeout(TURN_LIMIT,reader)=>r.ok(),
                r=stop_rx=>{if let Ok(r)=r{why=r;}None},
            };
            let stopped=outcome.is_none();
            if stopped{kill_tree(&mut child).await;}
            let status=child.wait().await.ok();
            runner.update(&id,|m|{
                m.activity=None;
                match &outcome{
                    Some(Some((text,error,_)))=>{if !text.is_empty(){m.last_message=phone_text(text);}m.status=if *error{"failed".into()}else{"idle".into()};}
                    Some(None)=>m.status=if status.is_some_and(|s|s.success()){"idle".into()}else{"failed".into()},
                    None=>{m.status="interrupted".into();m.last_message=why.into();}
                }
            });
            if let Ok(mut s)=runner.state.lock(){if let Some(e)=s.managed.get_mut(&id){e.stop=None;}}
            runner.save();
            let rate_limited=matches!(&outcome,Some(Some((text,true,limited))) if *limited||crate::queue::is_rate_limited(text));
            let end=match &outcome{None=>"interrupted",_ if rate_limited=>"rate_limited",Some(Some((_,true,_)))=>"failed",Some(None) if !status.is_some_and(|s|s.success())=>"failed",_=>"turn_ended"};
            runner.observe_end(&id,end);
            // Task queue: record the outcome; failures and stops pause the folder's queue.
            let task=runner.state.lock().ok().and_then(|mut s|s.managed.get_mut(&id).and_then(|e|e.task.take()));
            if let (Some(task),Some(queue))=(task,&runner.queue){
                let outcome=match end{"turn_ended"=>"done","interrupted"=>"interrupted","rate_limited"=>"rate_limited",_=>"failed"};
                let resume_at=if outcome=="rate_limited"{
                    outcome_text(&outcome_ref(&runner,&id)).and_then(|t|crate::queue::reset_from_text(&t)).or_else(||runner.reset_time())
                }else{None};
                if let Ok(mut q)=queue.lock(){let _=q.finish(&task,outcome,resume_at,crate::contract::now_ms());}
            }
        });
        Ok(())
    }
    fn on_init(&self,id:&str,session:&str){
        let agent=self.state.lock().ok().and_then(|s|s.managed.get(id).map(|e|e.info.agent.clone())).unwrap_or_else(claude_code);
        let key=session_key_for(&self.device,&agent,session);
        if let Ok(mut s)=self.state.lock(){
            s.native_hashes.insert(crate::contract::sha(session.as_bytes()));
            if let Some(e)=s.managed.get_mut(id){e.claude_session=Some(session.into());e.info.session_key=Some(key);e.info.updated_at=crate::contract::now_ms();}
            let ws=s.queue_sessions.iter().find(|(_,m)|m.as_str()==id).map(|(w,_)|w.clone());
            if let (Some(ws),Some(q))=(ws,&self.queue){if let Ok(q)=q.lock(){let _=q.set_session(&ws,session);}}
        }
        self.save();
    }
    fn update(&self,id:&str,f:impl FnOnce(&mut Managed)){
        if let Ok(mut s)=self.state.lock(){if let Some(e)=s.managed.get_mut(id){f(&mut e.info);e.info.updated_at=crate::contract::now_ms();}}
    }
    /// Agent shutting down: do not leave Claude running without its supervisor.
    pub fn stop_all(&self){self.stop_with("Stopped: the Pygg Sync agent on the PC closed.");}
    fn stop_with(&self,why:&'static str){
        if let Ok(mut s)=self.state.lock(){for e in s.managed.values_mut(){if let Some(tx)=e.stop.take(){let _=tx.send(why);}}}
    }
}
/// Keep ANTHROPIC_API_KEY for managed runs only when Claude Code itself would use it
/// interactively: the user approved that key (last 20 chars in `customApiKeyResponses.approved`
/// of ~/.claude.json), or there is no Claude login to fall back to.
pub fn use_env_api_key()->bool{
    let Ok(key)=std::env::var("ANTHROPIC_API_KEY")else{return true};
    let config=dirs::home_dir().and_then(|h|std::fs::read(h.join(".claude.json")).ok()).and_then(|b|serde_json::from_slice::<serde_json::Value>(&b).ok());
    let Some(config)=config else{return true};
    key_policy(&key,&config)
}
pub fn key_policy(key:&str,config:&serde_json::Value)->bool{
    let suffix:String=key.chars().rev().take(20).collect::<Vec<_>>().into_iter().rev().collect();
    let approved=config["customApiKeyResponses"]["approved"].as_array().is_some_and(|a|a.iter().any(|v|v.as_str()==Some(suffix.as_str())));
    let logged_in=config.get("oauthAccount").is_some_and(|v|!v.is_null());
    approved||!logged_in
}
pub fn valid_prompt(p:&str)->bool{
    !p.trim().is_empty()&&p.encode_utf16().count()<=MAX_PROMPT&&!p.chars().any(|c|c.is_control()&&!matches!(c,'\n'|'\t'|'\r'))
}
async fn kill_tree(child:&mut tokio::process::Child){
    #[cfg(windows)]
    if let Some(pid)=child.id(){
        let _=tokio::process::Command::new("taskkill").args(["/T","/F","/PID",&pid.to_string()]).stdout(Stdio::null()).stderr(Stdio::null()).creation_flags(0x08000000).status().await;
    }
    let _=child.kill().await;
}

/// Relay endpoint for the PC's command long-poll, next to the heartbeat endpoint.
pub fn commands_url(heartbeat:&reqwest::Url)->reqwest::Url{let mut u=heartbeat.clone();u.set_path("/v1/devices/commands");u}
/// One long-poll round trip. Errors and odd replies yield no commands.
/// Raw command objects (plaintext commands and end-to-end signed envelopes).
pub async fn poll_raw(client:&reqwest::Client,url:&reqwest::Url,token:&str)->Vec<serde_json::Value>{
    #[derive(Deserialize)]struct Reply{commands:Vec<serde_json::Value>}
    let Ok(r)=client.get(url.clone()).bearer_auth(token).timeout(Duration::from_secs(20)).send().await else{return vec![]};
    if !r.status().is_success(){return vec![];}
    r.json::<Reply>().await.map(|r|r.commands).unwrap_or_default().into_iter().take(10).collect()
}
pub async fn poll(client:&reqwest::Client,url:&reqwest::Url,token:&str)->Vec<Command>{
    #[derive(Deserialize)]struct Reply{commands:Vec<Command>}
    let Ok(r)=client.get(url.clone()).bearer_auth(token).timeout(Duration::from_secs(20)).send().await else{return vec![]};
    if !r.status().is_success(){return vec![];}
    r.json::<Reply>().await.map(|r|r.commands).unwrap_or_default().into_iter().take(10).collect()
}
/// Last reply of a managed session (used to read a reset time from a rate-limit message).
fn outcome_ref(runner:&Runner,id:&str)->Option<String>{runner.state.lock().ok()?.managed.get(id).map(|e|e.info.last_message.clone())}
fn outcome_text(text:&Option<String>)->Option<String>{text.clone()}
/// Windows: one job object per agent with KILL_ON_JOB_CLOSE. Each managed Claude process (and
/// the processes it starts) joins it, so when the agent exits for any reason, including a hard
/// kill, Windows ends them too instead of leaving an orphaned run. Best effort elsewhere.
#[cfg(windows)]
pub fn bind_to_agent(child:&tokio::process::Child){
    use std::sync::OnceLock;
    use windows_sys::Win32::{Foundation::HANDLE,System::JobObjects::{AssignProcessToJobObject,CreateJobObjectW,SetInformationJobObject,
        JobObjectExtendedLimitInformation,JOBOBJECT_EXTENDED_LIMIT_INFORMATION,JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE}};
    static JOB:OnceLock<usize>=OnceLock::new();
    let job=*JOB.get_or_init(||unsafe{
        // SAFETY: plain Win32 calls; the handle is kept for the agent's lifetime on purpose.
        let job=CreateJobObjectW(std::ptr::null(),std::ptr::null());
        if job.is_null(){return 0;}
        let mut info:JOBOBJECT_EXTENDED_LIMIT_INFORMATION=std::mem::zeroed();
        info.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(job,JobObjectExtendedLimitInformation,&info as *const _ as *const core::ffi::c_void,std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32);
        job as usize
    });
    if job==0{return;}
    if let Some(handle)=child.raw_handle(){
        // SAFETY: valid process handle owned by `child`, job handle created above.
        unsafe{AssignProcessToJobObject(job as HANDLE,handle as HANDLE);}
    }
}
#[cfg(not(windows))]
pub fn bind_to_agent(_child:&tokio::process::Child){}

/// Managed sessions kept on disk (`<dir>/managed.json`): what the phone lists and what it may resume.
/// A run that was still going when the agent stopped is loaded as interrupted. Entries older than
/// a day are dropped.
#[derive(Serialize,Deserialize)]
struct Saved{info:Managed,claude_session:Option<String>,cwd:PathBuf}
const RESTARTED:&str="Stopped: the agent on the PC restarted.";
const MANAGED_KEPT:i64=24*3_600_000;
fn load_managed(dir:&Path,now:i64)->HashMap<String,Entry>{
    let saved:Vec<Saved>=std::fs::read(dir.join("managed.json")).ok().filter(|b|b.len()<=512*1024)
        .and_then(|b|serde_json::from_slice(&b).ok()).unwrap_or_default();
    saved.into_iter().filter(|e|now.saturating_sub(e.info.updated_at)<MANAGED_KEPT&&e.cwd.is_absolute()).take(MAX_MANAGED).map(|mut e|{
        let cut_off=matches!(e.info.status.as_str(),"starting"|"running");
        if cut_off{e.info.status="interrupted".into();e.info.activity=None;e.info.last_message=RESTARTED.into();}
        (e.info.managed_id.clone(),Entry{info:e.info,claude_session:e.claude_session,cwd:e.cwd,stop:None,task:None,cut_off})
    }).collect()
}
fn save_managed(dir:&Path,managed:&HashMap<String,Entry>){
    let list:Vec<Saved>=managed.values().map(|e|Saved{info:e.info.clone(),claude_session:e.claude_session.clone(),cwd:e.cwd.clone()}).collect();
    if let Ok(body)=serde_json::to_vec(&list){
        let tmp=dir.join("managed.json.tmp");
        if std::fs::write(&tmp,body).is_ok(){let _=std::fs::rename(&tmp,dir.join("managed.json"));}
    }
}

/// Drop the oldest finished run when the table is full (runs in progress and queue runs stay).
fn make_room(s:&mut State){
    while s.managed.len()>=MAX_MANAGED{
        let queued:HashSet<String>=s.queue_sessions.values().cloned().collect();
        let Some(o)=s.managed.values().filter(|e|!matches!(e.info.status.as_str(),"starting"|"running")&&!queued.contains(&e.info.managed_id)).min_by_key(|e|e.info.updated_at).map(|e|e.info.managed_id.clone())else{break};
        s.managed.remove(&o);
    }
}

/// Told to Claude on runs started from the phone.
const ASK_PROMPT:&str="The user started this task from their phone and is away from the PC. When you need them to choose or confirm something, call the mcp__pygg__ask_user tool with multiple-choice questions instead of asking in your reply, then continue with their answer.";
/// The hook binary next to the agent serves the ask_user MCP tool.
fn ask_server()->Option<PathBuf>{
    let name=if cfg!(windows){"pygg-sync-hook.exe"}else{"pygg-sync-hook"};
    std::env::current_exe().ok()?.parent().map(|d|d.join(name)).filter(|p|p.is_file())
}
