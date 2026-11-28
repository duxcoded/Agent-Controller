//! "Always allow" rules chosen on the phone, for every agent with remote approvals (Claude Code,
//! Codex, Cursor, Qwen Code, Kiro).
//!
//! The PC decides what a rule may cover: the phone only picks one of the options this PC offered
//! with the prompt ("this session" or "this project"). Rules apply only where a prompt would have
//! gone to the phone (Away, or a run started from the phone); whoever sits at the PC still gets
//! the agent's own dialog.
//!
//! What can be remembered (the rule's *matcher*):
//! - Shell commands: the command's first word, plus its second word when that is a subcommand
//!   (`npm test`, `git status`, `cargo build`). Never for compound or redirected commands, masked
//!   or cut summaries, or commands that delete, change owners, escalate or run inline code.
//! - File edits and reads: any file of the project (project scope) or any file (session scope).
//! - Web fetches: the same host. MCP and other tools: the same tool.
//! - Questions (AskUserQuestion) are never remembered.
//!
//! Session rules live in memory. Project rules are kept in `rules.json`, MACed with a vault key,
//! so an agent session on this PC cannot add a rule by writing the file.
use serde::{Deserialize,Serialize};
use std::path::{Path,PathBuf};

pub const MAX_RULES:usize=64;
const SHELL:&[&str]=&["Bash","PowerShell","shell","exec","Shell","run_shell_command","execute_bash","executeBash"];
const FILES:&[&str]=&["Edit","MultiEdit","Write","NotebookEdit","apply_patch","Read","write_file","edit_file","replace","fsWrite","fsReplace","strReplace","readFile"];
/// Never remembered: deleting, permissions and ownership, privilege, disks, power, inline code.
const RISKY:&[&str]=&["rm","del","erase","rmdir","rd","remove-item","sudo","su","doas","runas","chmod","chown","icacls","takeown","dd","mkfs","format","diskpart","shutdown","reboot","stop-computer","restart-computer","kill","taskkill","stop-process","reg","setx","eval","invoke-expression","iex","start-process","xargs","env","nohup","powershell","pwsh","cmd","bash","sh","zsh"];
const INTERPRETERS:&[&str]=&["python","python3","py","node","deno","bun","ruby","perl","php","osascript","npx","pnpx","bunx","uvx"];
/// Subcommands that run whatever comes next: the rule must name the script too.
const RUNNERS:&[(&str,&str)]=&[("npm","run"),("npm","run-script"),("npm","exec"),("npm","x"),("pnpm","run"),("pnpm","exec"),("pnpm","dlx"),("yarn","run"),("yarn","exec"),("yarn","dlx"),("bun","run"),("bun","x"),("cargo","run"),("uv","run"),("poetry","run"),("pipx","run")];
/// Subcommands that change how later commands run, or install code: never remembered.
const NEVER:&[(&str,&str)]=&[("git","config"),("git","submodule"),("npm","config"),("npm","set"),("pip","config"),("cargo","install"),("npm","install"),("npm","i"),("pnpm","add"),("pnpm","install"),("yarn","add"),("pip","install"),("pip3","install")];
/// Files an agent must never be allowed to change on a rule: agent, hook and Pygg Sync
/// settings, keys, git internals and secrets.
pub fn sensitive_path(p:&str)->bool{
    let n=p.replace('\\',"/").to_ascii_lowercase();
    let n=if n.starts_with('/'){n}else{format!("/{n}")};
    ["/.claude","/.pygg-sync","/.ssh","/.gnupg","/.git/","/.codex","/.cursor","/.kiro","/.qwen","/.gemini","/.vscode","/.idea","/.config/","/appdata/","/.aws","/.azure","/.kube","/.npmrc","/.netrc","/.docker","/.env"]
        .iter().any(|k|n.contains(k))||n.ends_with(".pem")||n.ends_with(".key")||n.contains("settings.json")||n.contains("credentials")
}

#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Rule{pub id:String,pub provider:String,pub tool:String,pub matcher:String,pub label:String,
    /// Project folder (project scope) or session key (session scope).
    pub scope:String,pub target:String,pub created_at:i64,#[serde(default)]pub uses:u32}

/// What the prompt offers the phone, and what the PC applies if the phone picks it.
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct Offer{pub provider:String,pub tool:String,pub matcher:String,pub label:String,pub session_key:String,pub project:Option<PathBuf>}
#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct RememberOption{pub scope:String,pub label:String}
impl Offer{
    pub fn options(&self)->Vec<RememberOption>{
        let mut v=vec![RememberOption{scope:"session".into(),label:format!("{} · this session",self.label)}];
        if let Some(p)=&self.project{v.push(RememberOption{scope:"project".into(),label:format!("{} · {}",self.label,folder_name(p))});}
        v
    }
}
fn folder_name(p:&Path)->String{p.file_name().map(|n|n.to_string_lossy().into_owned()).unwrap_or_else(||"this project".into())}

fn compound(s:&str)->bool{["&&","||",";","|","`","$(","${",">","<","\n","\r","&"].iter().any(|op|s.contains(op))}
/// The command words a shell rule covers, or None when the command must always be asked.
pub fn shell_prefix(command:&str)->Option<String>{
    let c=command.trim();
    // Quotes: the program may be a quoted path with spaces (`"C:\Program Files\…\node.exe"`),
    // which splitting on whitespace would cut into a prefix covering other programs.
    if c.is_empty()||compound(c)||c.ends_with('…')||c.contains("•••")||c.contains(['\'','"']){return None;}
    let words:Vec<&str>=c.split_whitespace().collect();
    let first=words[0];
    // An unquoted path that may go on after a space (`C:\Program Files\x.exe`): unclear which program runs.
    if first.contains(['/','\\'])&&words.get(1).is_some_and(|w|w.contains(['/','\\'])){return None;}
    let name=first.rsplit(['/','\\']).next().unwrap_or(first).to_ascii_lowercase();
    let name=name.strip_suffix(".exe").unwrap_or(&name).to_string();
    if RISKY.contains(&name.as_str())||first.contains('=')||first.starts_with('.'){return None;}
    // A flag right after the command (`git -c …`, `git --version`) changes what runs: ask.
    if words.get(1).is_some_and(|w|w.starts_with('-')){return None;}
    let sub=words.get(1).filter(|w|!w.contains(['/','\\','.','"','='])&&w.chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,'-'|'_'|':')));
    if let Some(s)=sub{
        let s:&str=s;
        if NEVER.iter().any(|(c,x)|*c==name&&*x==s){return None;}
        if RUNNERS.iter().any(|(c,x)|*c==name&&*x==s){
            let script=words.get(2).filter(|w|!w.starts_with('-')&&w.chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,'-'|'_'|':'|'.'|'@'|'/')))?;
            return Some(format!("{first} {s} {script}"));
        }
    }
    if INTERPRETERS.contains(&name.as_str()){
        // `python manage.py`-style scripts are fine to name; inline code (-c, -e) never is.
        let script=words.get(1).filter(|w|!w.starts_with('-'))?;
        return Some(format!("{first} {script}"));
    }
    Some(match sub{Some(s)=>format!("{first} {s}"),None=>first.to_string()})
}
fn host(url:&str)->Option<String>{
    let rest=url.split_once("://")?.1;
    let h=rest.split(['/','?','#']).next()?.rsplit('@').next()?.to_ascii_lowercase();
    (!h.is_empty()&&h.chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,'.'|'-'|':'))).then_some(h)
}
/// The matcher and label a rule for this prompt would have, or None (always ask).
pub fn matcher_for(tool:&str,summary:&str)->Option<(String,String)>{
    if tool=="AskUserQuestion"{return None;}
    if SHELL.contains(&tool){let p=shell_prefix(summary)?;return Some((format!("shell:{p}"),format!("{p} …")));}
    if FILES.contains(&tool){
        if sensitive_path(summary){return None;}
        let verb=if matches!(tool,"Read"|"readFile"){"Read files"}else{"Edit files"};
        return Some((format!("files:{verb}"),verb.into()));
    }
    if tool=="WebFetch"{let h=host(summary)?;return Some((format!("web:{h}"),format!("Fetch from {h}")));}
    Some((format!("tool:{tool}"),format!("Use {tool}")))
}
fn matches(rule:&Rule,provider:&str,tool:&str,summary:&str,session_key:&str,workdir:Option<&Path>)->bool{
    if rule.provider!=provider||rule.tool!=tool{return false;}
    let in_scope=match rule.scope.as_str(){
        "session"=>rule.target==session_key,
        "project"=>workdir.is_some_and(|w|same_dir(w,Path::new(&rule.target))),
        _=>false,
    };
    if !in_scope{return false;}
    match rule.matcher.split_once(':'){
        // A stored prefix with a quote (saved before quotes were refused) never matches.
        Some(("shell",prefix))=>!prefix.contains(['\'','"'])&&shell_prefix(summary).is_some()&&(summary.trim()==prefix||summary.trim().starts_with(&format!("{prefix} "))),
        // Never sensitive files; inside the project, or inside the session's folder when known.
        Some(("files",_))=>!sensitive_path(summary)&&match rule.scope.as_str(){
            "project"=>file_inside(summary,Path::new(&rule.target)),
            _=>workdir.is_none_or(|w|file_inside(summary,w)),
        },
        Some(("web",h))=>host(summary).as_deref()==Some(h),
        Some(("tool",t))=>t==tool,
        _=>false,
    }
}
fn same_dir(a:&Path,b:&Path)->bool{
    let n=|p:&Path|p.to_string_lossy().replace('\\',"/").trim_end_matches('/').to_lowercase();
    n(a)==n(b)
}
/// A file path inside the project folder (relative paths count as inside; `..` never does).
fn file_inside(path:&str,project:&Path)->bool{
    let p=path.trim();
    if p.is_empty()||p.ends_with('…')||p.split(['/','\\']).any(|c|c==".."){return false;}
    let abs=Path::new(p).is_absolute()||p.starts_with('/')||p.chars().nth(1)==Some(':');
    if !abs{return true;}
    let n=|s:&str|s.replace('\\',"/").to_lowercase();
    let root=n(&project.to_string_lossy());let root=root.trim_end_matches('/');
    n(p).starts_with(&format!("{root}/"))
}

#[derive(Serialize,Deserialize)]
struct Saved{rules:Vec<Rule>,tag:String}
pub fn path(dir:&Path)->PathBuf{dir.join("rules.json")}
fn tag(key:&[u8],rules:&[Rule])->String{crate::trust::to_hex(&pygg_sync_e2ee::mac(key,&serde_json::to_vec(rules).unwrap_or_default()))}
/// Project rules from disk; a file without a valid tag counts as empty (and is reported).
pub fn load(dir:&Path,key:&[u8])->(Vec<Rule>,bool){
    // The vault keeps the hash of the last list saved: an older copy put back is refused.
    let anchor=crate::trust::anchor_get(dir,"rules");
    let Ok(bytes)=std::fs::read(path(dir))else{return (vec![],anchor.is_some())};
    match serde_json::from_slice::<Saved>(&bytes){
        Ok(s) if s.rules.len()<=MAX_RULES&&crate::trust::hex(&s.tag).is_some_and(|t|pygg_sync_e2ee::mac_ok(key,&serde_json::to_vec(&s.rules).unwrap_or_default(),&t))=>{
            let text=String::from_utf8_lossy(&serde_json::to_vec(&s.rules).unwrap_or_default()).into_owned();
            match &anchor{Some(a) if *a!=crate::trust::digest(&text)=>(vec![],true),_=>(s.rules,false)}
        }
        _=>(vec![],true),
    }
}
pub fn save(dir:&Path,key:&[u8],rules:&[Rule])->anyhow::Result<()>{
    let body=serde_json::to_vec(&Saved{rules:rules.to_vec(),tag:tag(key,rules)})?;
    let tmp=dir.join("rules.json.tmp");std::fs::write(&tmp,body)?;std::fs::rename(tmp,path(dir))?;
    crate::trust::anchor_set(dir,"rules",&crate::trust::digest(&String::from_utf8_lossy(&serde_json::to_vec(rules)?)))
}
/// Remove one project rule (desktop app).
pub fn remove(dir:&Path,key:&[u8],id:&str)->anyhow::Result<bool>{
    let (mut rules,_)=load(dir,key);let before=rules.len();
    rules.retain(|r|r.id!=id);
    if rules.len()!=before{save(dir,key,&rules)?;}
    Ok(rules.len()!=before)
}

/// The agent's rules: session rules in memory, project rules from `rules.json` (re-read when
/// the desktop app changes it). Without a vault key only session rules are offered.
#[derive(Default)]
pub struct Rules{dir:Option<PathBuf>,key:Option<Vec<u8>>,session:Vec<Rule>,project:Vec<Rule>,mtime:Option<std::time::SystemTime>}
impl Rules{
    pub fn open(dir:&Path,key:Option<Vec<u8>>)->Self{
        let mut r=Rules{dir:Some(dir.to_path_buf()),key,..Default::default()};r.reload();r
    }
    pub fn persistent(&self)->bool{self.dir.is_some()&&self.key.is_some()}
    fn reload(&mut self){
        let (Some(dir),Some(key))=(&self.dir,&self.key)else{return};
        let mtime=std::fs::metadata(path(dir)).and_then(|m|m.modified()).ok();
        if mtime!=self.mtime||mtime.is_none(){self.project=load(dir,key).0;self.mtime=mtime;}
    }
    /// A rule allows this prompt (and its use is counted).
    pub fn allows(&mut self,provider:&str,tool:&str,summary:&str,session_key:&str,workdir:Option<&Path>)->bool{
        self.reload();
        if let Some(r)=self.session.iter_mut().find(|r|matches(r,provider,tool,summary,session_key,workdir)){r.uses=r.uses.saturating_add(1);return true;}
        if self.project.iter().any(|r|matches(r,provider,tool,summary,session_key,workdir)){return true;}
        false
    }
    /// The phone picked `scope` for this offer.
    pub fn add(&mut self,offer:&Offer,scope:&str,now:i64)->bool{
        let (target,list_is_project)=match scope{
            "session"=>(offer.session_key.clone(),false),
            "project" if self.persistent()=>match &offer.project{Some(p)=>(p.to_string_lossy().into_owned(),true),None=>return false},
            _=>return false,
        };
        let rule=Rule{id:uuid::Uuid::new_v4().to_string(),provider:offer.provider.clone(),tool:offer.tool.clone(),matcher:offer.matcher.clone(),label:offer.label.clone(),scope:scope.into(),target,created_at:now,uses:0};
        if list_is_project{
            self.reload();
            if self.project.iter().any(|r|r.provider==rule.provider&&r.tool==rule.tool&&r.matcher==rule.matcher&&r.target==rule.target){return true;}
            if self.project.len()>=MAX_RULES{return false;}
            self.project.push(rule);
            let (Some(dir),Some(key))=(&self.dir,&self.key)else{return false};
            if save(dir,key,&self.project).is_err(){self.project.pop();return false;}
            self.mtime=std::fs::metadata(path(dir)).and_then(|m|m.modified()).ok();
        }else{
            if self.session.len()>=MAX_RULES{self.session.remove(0);}
            self.session.push(rule);
        }
        true
    }
}
