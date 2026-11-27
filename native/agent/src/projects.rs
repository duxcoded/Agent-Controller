//! Projects (FR-08): sessions grouped by project folder, read-only git status and the latest
//! test/build result the AI agent ran.
//!
//! Privacy (decided with the user): the full folder path never leaves this PC. The relay gets the
//! folder name, the branch, relative paths of changed files and line counts. File content leaves
//! only when the user asks for one file's diff from the phone (≤20 KB, redacted, only for a file
//! that is in the current changed list). Git runs read-only commands only, without locks or
//! prompts, never touching the network.
use anyhow::{Context,Result};
use rusqlite::{Connection,OptionalExtension,params};
use serde::{Deserialize,Serialize};
use std::{collections::HashMap,path::{Path,PathBuf},process::Stdio,sync::{Arc,Mutex},time::Duration};

pub const MAX_PROJECTS:usize=10;
pub const MAX_FILES:usize=20;
pub const MAX_DIFF:usize=20*1024;
pub const ACTIVE_MS:i64=30*60_000;

#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Check{pub kind:String,pub tool:String,#[serde(default,skip_serializing_if="Option::is_none")]pub passed:Option<u32>,#[serde(default,skip_serializing_if="Option::is_none")]pub failed:Option<u32>,pub ok:bool}
impl Check{
    pub fn valid(&self)->bool{
        matches!(self.kind.as_str(),"test"|"build")&&matches!(self.tool.as_str(),"npm"|"node"|"cargo"|"pytest"|"go"|"flutter"|"dotnet"|"jvm"|"tsc")
    }
}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct LastCheck{pub kind:String,pub tool:String,pub passed:Option<u32>,pub failed:Option<u32>,pub ok:bool,pub at:i64}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct FileChange{pub path:String,pub status:String,pub added:Option<u32>,pub deleted:Option<u32>}
#[derive(Clone,Debug,Default,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Git{pub branch:Option<String>,pub ahead:Option<u32>,pub behind:Option<u32>,pub files:Vec<FileChange>,pub more_files:u32}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct ProjectView{pub project_id:String,pub name:String,pub branch:Option<String>,pub ahead:Option<u32>,pub behind:Option<u32>,
    pub files:Vec<FileChange>,pub more_files:u32,pub last_check:Option<LastCheck>,pub updated_at:i64}

/// Stable id for a folder: first 16 hex of sha256 of its normalised path. Not reversible.
pub fn project_id(path:&str)->String{
    let p=path.trim_end_matches(['/','\\']);
    let p=if cfg!(windows){p.replace('/',"\\").to_lowercase()}else{p.to_string()};
    crate::contract::sha(p.as_bytes())[..16].to_string()
}
pub fn valid_workdir(v:&str)->bool{v.len()<=1024&&!v.chars().any(char::is_control)&&Path::new(v).is_absolute()}

/// Local table of project folders, in the session store's database file.
pub struct Projects{db:Mutex<Connection>,views:Mutex<HashMap<String,ProjectView>>}
impl Projects{
    pub fn open(path:&Path)->Result<Self>{
        let db=Connection::open(path)?;
        db.busy_timeout(Duration::from_millis(300))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS projects(project_id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL,
            last_seen INTEGER NOT NULL, last_check TEXT, check_at INTEGER);")?;
        Ok(Projects{db:Mutex::new(db),views:Mutex::new(HashMap::new())})
    }
    /// Record a hook event's folder (and its test/build summary).
    pub fn observe(&self,workdir:&str,name:&str,check:Option<&Check>,now:i64)->Result<()>{
        if !valid_workdir(workdir)||!crate::contract::valid_project(name){return Ok(());}
        let id=project_id(workdir);
        let db=self.db.lock().map_err(|_|anyhow::anyhow!("projects unavailable"))?;
        db.execute("INSERT INTO projects(project_id,name,path,last_seen) VALUES(?1,?2,?3,?4)
            ON CONFLICT(project_id) DO UPDATE SET name=excluded.name,path=excluded.path,last_seen=excluded.last_seen",params![id,name,workdir,now])?;
        if let Some(c)=check.filter(|c|c.valid()){
            db.execute("UPDATE projects SET last_check=?2,check_at=?3 WHERE project_id=?1",params![id,serde_json::to_string(c)?,now])?;
        }
        Ok(())
    }
    /// Folders with activity in the last 30 minutes, newest first.
    pub fn recent(&self,now:i64)->Result<Vec<(String,String,PathBuf,Option<LastCheck>)>>{
        let db=self.db.lock().map_err(|_|anyhow::anyhow!("projects unavailable"))?;
        let mut q=db.prepare("SELECT project_id,name,path,last_check,check_at FROM projects WHERE last_seen>?1 ORDER BY last_seen DESC LIMIT ?2")?;
        let rows=q.query_map(params![now-ACTIVE_MS,MAX_PROJECTS as i64],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?,r.get::<_,Option<String>>(3)?,r.get::<_,Option<i64>>(4)?)))?;
        let mut out=vec![];
        for row in rows{
            let (id,name,path,check,at)=row?;
            let last=check.and_then(|c|serde_json::from_str::<Check>(&c).ok()).zip(at).map(|(c,at)|LastCheck{kind:c.kind,tool:c.tool,passed:c.passed,failed:c.failed,ok:c.ok,at});
            out.push((id,name,PathBuf::from(path),last));
        }
        Ok(out)
    }
    fn path_of(&self,id:&str)->Option<PathBuf>{
        self.db.lock().ok()?.query_row("SELECT path FROM projects WHERE project_id=?1",[id],|r|r.get::<_,String>(0)).optional().ok().flatten().map(PathBuf::from)
    }
    pub fn set_views(&self,views:Vec<ProjectView>){if let Ok(mut m)=self.views.lock(){*m=views.into_iter().map(|v|(v.project_id.clone(),v)).collect();}}
    pub fn views(&self)->Vec<ProjectView>{
        let mut v:Vec<ProjectView>=self.views.lock().map(|m|m.values().cloned().collect()).unwrap_or_default();
        v.sort_by(|a,b|b.updated_at.cmp(&a.updated_at));v
    }
    /// Diff of one changed file, only if it is in the project's current changed list.
    pub async fn diff(self:&Arc<Self>,project:&str,file:&str)->Result<(String,bool)>{
        let listed=self.views.lock().ok().and_then(|m|m.get(project).map(|v|v.files.iter().any(|f|f.path==file))).unwrap_or(false);
        anyhow::ensure!(listed,"file is not in the changed list");
        let root=self.path_of(project).context("unknown project")?;
        // Changed paths come from `git status`, relative to the repo root; a
        // project can be a subfolder, so run the diff from the root too.
        let top=git(&root,&["rev-parse","--show-toplevel"]).await.ok()
            .map(|s|PathBuf::from(s.trim())).filter(|p|!p.as_os_str().is_empty()).unwrap_or(root);
        let root=top;
        let status=self.views.lock().ok().and_then(|m|m.get(project)?.files.iter().find(|f|f.path==file).map(|f|f.status.clone())).unwrap_or_default();
        let out=if status=="?"{
            let null=if cfg!(windows){"NUL"}else{"/dev/null"};
            git(&root,&["diff","--no-color","--no-index","--",null,file]).await?
        }else{git(&root,&["diff","--no-color","HEAD","--",file]).await?};
        Ok(clip_diff(&out))
    }
}
/// Redact each line and cut at MAX_DIFF bytes on a line boundary.
pub fn clip_diff(text:&str)->(String,bool){
    let mut out=String::new();let mut truncated=false;
    for line in text.lines(){
        let l=pygg_sync_hook::redact(line);
        if out.len()+l.len()+1>MAX_DIFF{truncated=true;break;}
        out.push_str(&l);out.push('\n');
    }
    (out,truncated)
}
/// Read-only git command in `root`: no optional locks, no prompts, no pager, bounded time and output.
pub async fn git(root:&Path,args:&[&str])->Result<String>{
    let mut cmd=tokio::process::Command::new("git");
    cmd.arg("-C").arg(root).args(["--no-optional-locks","-c","core.quotepath=off","-c","color.ui=false"]).args(args)
        .env("GIT_OPTIONAL_LOCKS","0").env("GIT_TERMINAL_PROMPT","0").env("GIT_PAGER","cat")
        .stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
    #[cfg(windows)]{cmd.creation_flags(0x08000000);}
    let out=tokio::time::timeout(Duration::from_secs(5),cmd.output()).await.context("git timed out")??;
    // `git diff --no-index` exits 1 when files differ.
    anyhow::ensure!(out.status.success()||out.status.code()==Some(1),"git failed");
    let mut bytes=out.stdout;bytes.truncate(4*1024*1024);
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}
fn clean_path(p:&str)->Option<String>{
    let p=p.trim().trim_matches('"');
    (!p.is_empty()&&p.len()<=200&&!p.chars().any(char::is_control)).then(||p.replace('\\',"/"))
}
/// Parse `git status --porcelain=v1 -b` and `git diff --numstat HEAD`.
pub fn parse_git(status:&str,numstat:&str)->Git{
    let mut g=Git::default();
    let mut counts:HashMap<String,(Option<u32>,Option<u32>)>=HashMap::new();
    for line in numstat.lines(){
        let mut it=line.splitn(3,'\t');
        let (Some(a),Some(d),Some(p))=(it.next(),it.next(),it.next())else{continue};
        let p=p.rsplit(" => ").next().unwrap_or(p).trim_end_matches('}');
        if let Some(p)=clean_path(p){counts.insert(p,(a.parse().ok(),d.parse().ok()));}
    }
    let mut files=vec![];
    for line in status.lines(){
        if let Some(head)=line.strip_prefix("## "){
            let (branch,rest)=head.split_once("...").map(|(b,r)|(b,Some(r))).unwrap_or((head.split(' ').next().unwrap_or(head),None));
            if !branch.starts_with("HEAD (no branch)")&&!branch.is_empty(){g.branch=Some(branch.replace("No commits yet on ","").chars().take(100).collect());}
            if let Some(r)=rest{
                let num=|k:&str|r.split(k).nth(1).and_then(|s|s.chars().take_while(char::is_ascii_digit).collect::<String>().parse().ok());
                g.ahead=num("ahead ").or(Some(0));g.behind=num("behind ").or(Some(0));
            }
            continue;
        }
        if line.len()<4{continue;}
        let code=&line[..2];
        let path=line[3..].rsplit(" -> ").next().unwrap_or(&line[3..]);
        let Some(path)=clean_path(path)else{continue};
        let status=if code=="??"{"?"}else if code.contains('A'){"A"}else if code.contains('D'){"D"}else if code.contains('R'){"R"}else{"M"};
        let (added,deleted)=counts.get(&path).copied().unwrap_or((None,None));
        files.push(FileChange{path,status:status.into(),added,deleted});
    }
    g.more_files=files.len().saturating_sub(MAX_FILES) as u32;
    files.truncate(MAX_FILES);g.files=files;g
}
/// Git summary of a folder; None when it is not a git work tree or git is unavailable.
pub async fn summary(root:&Path)->Option<Git>{
    let status=git(root,&["status","--porcelain=v1","-b","--untracked-files=normal"]).await.ok()?;
    let numstat=git(root,&["diff","--numstat","HEAD"]).await.unwrap_or_default();
    Some(parse_git(&status,&numstat))
}
/// Refresh views for recently active folders (called every ~30 s while sharing is on).
pub async fn refresh(projects:&Arc<Projects>,now:i64){
    let Ok(recent)=projects.recent(now)else{return};
    let mut views=vec![];
    for (id,name,path,last) in recent{
        let git=summary(&path).await.unwrap_or_default();
        views.push(ProjectView{project_id:id,name,branch:git.branch,ahead:git.ahead,behind:git.behind,files:git.files,more_files:git.more_files,last_check:last,updated_at:now});
    }
    projects.set_views(views);
}
/// "Share project status" (git + test/build). On by default.
pub fn sharing(dir:&Path)->bool{
    std::fs::read(dir.join("usage.json")).ok().and_then(|b|serde_json::from_slice::<serde_json::Value>(&b).ok()).and_then(|v|v["shareProjects"].as_bool()).unwrap_or(true)
}
pub fn set_sharing(dir:&Path,on:bool)->Result<()>{
    let path=dir.join("usage.json");
    let mut v=std::fs::read(&path).ok().and_then(|b|serde_json::from_slice::<serde_json::Value>(&b).ok()).filter(|v|v.is_object()).unwrap_or(serde_json::json!({}));
    v["shareProjects"]=serde_json::json!(on);
    std::fs::write(path,serde_json::to_vec(&v)?)?;Ok(())
}
/// Upload a requested diff to the relay (`POST /v1/devices/diffs`).
pub fn diff_body(command_id:&str,file:&str,text:&str,truncated:bool)->serde_json::Value{serde_json::json!({"commandId":command_id,"file":file,"text":text,"truncated":truncated})}
/// `body` as is, or sealed to the phone that asked (envelope::seal_reply).
pub async fn upload(client:&reqwest::Client,heartbeat:&reqwest::Url,token:&str,body:&serde_json::Value)->Result<()>{
    let mut url=heartbeat.clone();url.set_path("/v1/devices/diffs");
    let r=client.post(url).bearer_auth(token).json(body).send().await?;
    anyhow::ensure!(r.status().is_success(),"relay refused the diff");Ok(())
}
