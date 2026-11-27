//! One-click setup shared by the Desktop app and the `pygg-sync` CLI.
//!
//! Fail-open is the first rule: every hook command generated here exits 0 even when the hook
//! binary is missing, the agent is down or the relay is unreachable, so monitoring never blocks
//! the AI agent. Install and uninstall are idempotent and per-provider: one provider failing does
//! not stop the others, and only Pygg Sync's own hook entries are ever added or removed.
use anyhow::{Context,Result};
use serde_json::{json,Value};
use std::path::{Path,PathBuf};
use crate::{discovery,managed_hooks,setup};

/// Providers installed automatically, with the host label used for their hook.
pub const AUTO:&[(&str,&str,&str)]=&[("claude-code","terminal","Claude Code"),("cursor","cursor","Cursor"),("codex","terminal","Codex"),
    ("gemini-cli","terminal","Gemini CLI"),("qwen-code","terminal","Qwen Code"),("droid","terminal","Factory Droid"),("kiro","kiro","Kiro"),
    ("grok","terminal","Grok"),("qoder","terminal","Qoder"),("kimi","terminal","Kimi Code"),
    ("opencode","terminal","OpenCode"),("kilo-code","terminal","Kilo Code"),("pi","terminal","Pi")];
/// Providers that still need reviewed manual setup (Advanced).
pub const MANUAL:&[(&str,&str)]=&[("github-copilot","GitHub Copilot"),("windsurf","Windsurf"),("antigravity","Antigravity")];

/// How each provider is connected.
/// - settings: our entries inside the agent's own hook settings file (managed_hooks).
/// - owned: a whole file of our own in a folder the agent loads (hook file or plugin).
/// - kimi: a marked block in ~/.kimi-code/config.toml.
fn method(provider:&str)->&'static str{
    match provider{"kiro"|"grok"|"opencode"|"kilo-code"|"pi"=>"owned","kimi"=>"kimi",_=>"settings"}
}
/// Agent folder (must exist: the agent is installed) and our file inside it.
fn owned_paths(home:&Path,provider:&str)->Option<(PathBuf,PathBuf)>{
    let (base,file):(&[&str],&[&str])=match provider{
        "kiro"=>(&[".kiro"],&["hooks","pygg-sync.json"]),
        // Grok merges every ~/.grok/hooks/*.json.
        "grok"=>(&[".grok"],&["hooks","pygg-sync.json"]),
        "opencode"=>(&[".config","opencode"],&["plugins","pygg-sync.js"]),
        "kilo-code"=>(&[".config","kilo"],&["plugin","pygg-sync.js"]),
        "pi"=>(&[".pi","agent"],&["extensions","pygg-sync.ts"]),
        "kimi"=>(&[".kimi-code"],&["config.toml"]),
        _=>return None,
    };
    let dir=base.iter().fold(home.to_path_buf(),|p,s|p.join(s));
    let path=file.iter().fold(dir.clone(),|p,s|p.join(s));
    Some((dir,path))
}
fn config_dir(home:&Path,provider:&str)->Option<PathBuf>{
    owned_paths(home,provider).map(|p|p.0).or_else(||managed_hooks::config_file(provider).ok().map(|c|home.join(c.0)))
}

/// Shell that actually runs the provider's hook command.
/// Claude Code uses bash (Git Bash on Windows); Cursor and Codex use PowerShell on Windows
/// (verified for Codex 0.163: hooks run through PowerShell and stdin reaches `& 'exe'`).
/// Gemini CLI runs hooks through PowerShell (shell-utils.ts); Qwen Code is told to use PowerShell;
/// Factory Droid uses cmd.exe (ComSpec); Qoder uses Git Bash like Claude Code (seen in its log).
/// Kiro, Grok and Kimi do not document it, so their
/// command is a short path without quotes that cmd.exe and PowerShell both run.
pub fn shell_for(provider:&str)->&'static str{
    if !cfg!(windows){return "posix";}
    match provider{"cursor"|"codex"|"gemini-cli"|"qwen-code"=>"powershell","droid"=>"cmd","kiro"|"grok"|"kimi"=>"bare",_=>"posix"}
}
/// Windows 8.3 path (no spaces), for agents whose hook shell is unknown.
#[cfg(windows)]
fn short_path(p:&Path)->Option<PathBuf>{
    use std::os::windows::ffi::{OsStrExt,OsStringExt};
    let wide:Vec<u16>=p.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut buf=vec![0u16;1024];
    let n=unsafe{windows_sys::Win32::Storage::FileSystem::GetShortPathNameW(wide.as_ptr(),buf.as_mut_ptr(),buf.len() as u32)} as usize;
    (n>0&&n<buf.len()).then(||PathBuf::from(std::ffi::OsString::from_wide(&buf[..n])))
}
#[cfg(not(windows))]
fn short_path(p:&Path)->Option<PathBuf>{Some(p.to_path_buf())}

/// Remove Windows verbatim prefixes so shells can run the path.
pub fn plain_path(p:&Path)->PathBuf{
    let s=p.to_string_lossy();
    if let Some(rest)=s.strip_prefix(r"\\?\UNC\"){PathBuf::from(format!(r"\\{rest}"))}
    else if let Some(rest)=s.strip_prefix(r"\\?\"){PathBuf::from(rest)}
    else{p.to_path_buf()}
}
fn hook_for(provider:&str,hook:&Path)->Result<PathBuf>{
    let hook=plain_path(hook);
    if shell_for(provider)!="bare"{return Ok(hook);}
    // Shorten only the folder: the file name keeps "pygg-sync-hook", which marks our entries.
    let name=hook.file_name().context("no file name")?;
    Ok(short_path(hook.parent().context("no folder")?).context("no short path for the hook")?.join(name))
}
/// Hook configuration plan (settings and owned hook files). Plugins and Kimi have no plan.
pub fn plan_for(provider:&str,hook:&Path)->Result<Value>{
    let host=AUTO.iter().find(|a|a.0==provider).map(|a|a.1).context("manual setup only")?;
    setup::plan(provider,host,shell_for(provider),&hook_for(provider,hook)?,false)
}
const PLUGIN_JS:&str=include_str!("../assets/opencode-plugin.js");
const PLUGIN_PI:&str=include_str!("../assets/pi-extension.ts");
const KIMI_BEGIN:&str="# >>> pygg-sync hooks (managed by Pygg Sync; removed on uninstall)";
const KIMI_END:&str="# <<< pygg-sync hooks";
const KIMI_EVENTS:&[&str]=&["SessionStart","UserPromptSubmit","PostToolUse","Stop","Interrupt","SessionEnd"];
fn kimi_block(hook:&Path)->Result<String>{
    // Windows: a short path, no quotes. macOS/Linux: the POSIX form ('…' kimi terminal || true).
    let shell=shell_for("kimi");
    let exe=setup::quote(hook,shell)?;
    let command=if shell=="posix"{format!("{exe} kimi terminal || true")}else{format!("{exe} kimi terminal")};
    // TOML basic string: escape backslashes and double quotes (the POSIX form has single quotes).
    let command=command.replace('\\',"\\\\").replace('"',"\\\"");
    let mut out=format!("{KIMI_BEGIN}\n");
    for e in KIMI_EVENTS{out.push_str(&format!("[[hooks]]\nevent = '{e}'\ncommand = \"{command}\"\ntimeout = 5\n\n"));}
    out.push_str(KIMI_END);out.push('\n');Ok(out)
}
fn strip_kimi(text:&str)->String{
    let mut out=String::new();let mut skip=false;
    for line in text.split_inclusive('\n'){
        if line.trim_end()==KIMI_BEGIN{skip=true;continue;}
        if skip{if line.trim_end()==KIMI_END{skip=false;}continue;}
        out.push_str(line);
    }
    out
}
/// The exact content of our own file (owned providers).
fn owned_content(provider:&str,hook:&Path)->Result<Vec<u8>>{
    let js=|t:&str|->Result<Vec<u8>>{
        let h=serde_json::to_string(&plain_path(hook).to_string_lossy())?;
        Ok(t.replace("__PYGG_HOOK__",&h).replace("__PYGG_PROVIDER__",&serde_json::to_string(provider)?).into_bytes())
    };
    match provider{
        "opencode"|"kilo-code"=>js(PLUGIN_JS),
        "pi"=>js(PLUGIN_PI),
        _=>{let mut b=serde_json::to_vec_pretty(&plan_for(provider,hook)?["config"])?;b.push(b'\n');Ok(b)}
    }
}
/// Cursor with its approval hooks (beforeShellExecution/beforeMCPExecution): installed only while
/// the user is Away, removed as soon as Away ends, so Cursor at the PC is never affected.
pub fn cursor_plan(hook:&Path,approvals:bool)->Result<Value>{
    let mut events=vec!["sessionStart","beforeSubmitPrompt","postToolUse","stop","sessionEnd"];
    if approvals{events.extend(["beforeShellExecution","beforeMCPExecution"]);}
    setup::plan_events("cursor","cursor",shell_for("cursor"),&plain_path(hook),&events)
}
/// Switch Cursor's approval hooks on or off, only if Pygg Sync monitoring is installed for Cursor.
pub fn set_cursor_approvals(home:&Path,dir:&Path,hook:&Path,on:bool)->Result<bool>{
    let base=cursor_plan(hook,false)?;let full=cursor_plan(hook,true)?;
    let installed=|p:&Value|managed_hooks::semantic_state(home,p).is_ok_and(|v|v["state"]=="installed");
    if !installed(&base)&&!installed(&full){return Ok(false);}
    managed_hooks::ensure_installed(home,dir,if on{&full}else{&base},false)?;Ok(true)
}
/// Detected providers: config directory present, CLI on PATH, editor or extension installed.
pub fn detect(home:&Path)->Vec<(&'static str,bool)>{
    let (_,candidates)=discovery::inventory();
    let seen=|id:&str|candidates.iter().any(|c|c.id==id||c.host==id);
    AUTO.iter().map(|&(p,_,_)|(p,config_dir(home,p).is_some_and(|d|d.is_dir())||seen(p)))
        .chain(MANUAL.iter().map(|&(p,_)|(p,seen(p)))).collect()
}
fn label(provider:&str)->&'static str{
    AUTO.iter().find(|a|a.0==provider).map(|a|a.2).or_else(||MANUAL.iter().find(|a|a.0==provider).map(|a|a.1)).unwrap_or("Unknown")
}
/// installed / outdated / not_installed for one automatic provider, without changing anything.
fn state_of(home:&Path,provider:&str,hook:&Path)->Result<&'static str>{
    match method(provider){
        "owned"=>{
            let (_,path)=owned_paths(home,provider).context("no path")?;
            Ok(match std::fs::read(&path){Ok(b) if b==owned_content(provider,hook)?=>"installed",Ok(_)=>"outdated",Err(_)=>"not_installed"})
        }
        "kimi"=>{
            let (_,path)=owned_paths(home,provider).context("no path")?;
            let text=std::fs::read_to_string(&path).unwrap_or_default();
            Ok(if text.contains(&kimi_block(&hook_for(provider,hook)?)?){"installed"}else if text.contains(KIMI_BEGIN){"outdated"}else{"not_installed"})
        }
        _=>{
            let v=managed_hooks::semantic_state(home,&plan_for(provider,hook)?)?;
            Ok(match v["state"].as_str(){Some("installed")=>"installed",Some("outdated")=>"outdated",_=>"not_installed"})
        }
    }
}
fn write_atomic(path:&Path,bytes:&[u8])->Result<()>{
    std::fs::create_dir_all(path.parent().context("no parent")?)?;
    let tmp=path.with_extension("pygg-sync.tmp");
    std::fs::write(&tmp,bytes)?;std::fs::rename(&tmp,path)?;Ok(())
}
fn agent_dir_ok(dir:&Path)->Result<()>{
    let meta=std::fs::symlink_metadata(dir).context("provider configuration directory not found")?;
    anyhow::ensure!(meta.is_dir()&&!meta.file_type().is_symlink(),"unsupported config directory");Ok(())
}
fn install_one(home:&Path,dir:&Path,provider:&str,hook:&Path)->Result<Value>{
    let done=|changed:bool,path:&Path|json!({"provider":provider,"state":"installed","changed":changed,"path":path.to_string_lossy()});
    match method(provider){
        "owned"=>{
            let (agent,path)=owned_paths(home,provider).context("no path")?;
            agent_dir_ok(&agent)?;
            let want=owned_content(provider,hook)?;
            if std::fs::read(&path).is_ok_and(|b|b==want){return Ok(done(false,&path));}
            write_atomic(&path,&want)?;Ok(done(true,&path))
        }
        "kimi"=>{
            let (agent,path)=owned_paths(home,provider).context("no path")?;
            agent_dir_ok(&agent)?;
            let text=match std::fs::read_to_string(&path){Ok(t)=>t,Err(e) if e.kind()==std::io::ErrorKind::NotFound=>String::new(),Err(e)=>return Err(e.into())};
            let block=kimi_block(&hook_for(provider,hook)?)?;
            if text.contains(&block){return Ok(done(false,&path));}
            let mut next=strip_kimi(&text);
            if !next.is_empty()&&!next.ends_with('\n'){next.push('\n');}
            if !next.trim().is_empty(){next.push('\n');}else{next.clear();}
            next.push_str(&block);
            // One copy of the user's config as it was before Pygg Sync first touched it.
            let backup=agent.join(".pygg-sync.bak");
            if !text.is_empty()&&!backup.exists(){let _=std::fs::write(&backup,&text);}
            write_atomic(&path,next.as_bytes())?;Ok(done(true,&path))
        }
        _=>managed_hooks::ensure_installed(home,dir,&plan_for(provider,hook)?,false),
    }
}
fn remove_one(home:&Path,dir:&Path,provider:&str)->Result<Value>{
    let gone=|changed:bool|json!({"provider":provider,"state":"not_installed","changed":changed});
    match method(provider){
        "owned"=>{
            let (_,path)=owned_paths(home,provider).context("no path")?;
            match std::fs::remove_file(&path){Ok(())=>Ok(gone(true)),Err(e) if e.kind()==std::io::ErrorKind::NotFound=>Ok(gone(false)),Err(e)=>Err(e.into())}
        }
        "kimi"=>{
            let (agent,path)=owned_paths(home,provider).context("no path")?;
            let Ok(text)=std::fs::read_to_string(&path)else{return Ok(gone(false))};
            let next=strip_kimi(&text);
            let changed=next!=text;
            if changed{
                let mut next=next.trim_end_matches('\n').to_string();
                if !next.is_empty(){next.push('\n');}
                write_atomic(&path,next.as_bytes())?;
            }
            let _=std::fs::remove_file(agent.join(".pygg-sync.bak"));
            Ok(gone(changed))
        }
        _=>managed_hooks::ensure_removed(home,dir,provider),
    }
}
/// Per-provider state without changing anything.
pub fn status(home:&Path,hook:Option<&Path>)->Value{
    let agents:Vec<Value>=detect(home).into_iter().map(|(provider,detected)|{
        if !AUTO.iter().any(|a|a.0==provider){
            return json!({"provider":provider,"name":label(provider),"detected":detected,"automatic":false,"state":"manual"});
        }
        let state=match hook.map(|h|state_of(home,provider,h)){Some(Ok(s))=>json!(s),Some(Err(_))=>json!("attention"),None=>json!("unknown")};
        json!({"provider":provider,"name":label(provider),"detected":detected,"automatic":true,"state":state})
    }).collect();
    let monitoring=agents.iter().any(|a|a["state"]=="installed");
    json!({"agents":agents,"monitoring":monitoring})
}
/// Install or upgrade hooks for every detected automatic provider. Never aborts on one failure.
pub fn install(home:&Path,dir:&Path,hook:&Path)->Value{
    let collector=if pygg_sync_vault::supported(){
        match pygg_sync_vault::ensure_collector(){Ok(_)=>json!("ready"),Err(_)=>json!("unavailable")}
    }else{json!("environment")};
    let results:Vec<Value>=detect(home).into_iter().filter(|(p,_)|AUTO.iter().any(|a|a.0==*p)).map(|(provider,detected)|{
        if !detected{return json!({"provider":provider,"name":label(provider),"state":"not_detected","changed":false});}
        // Installed but never started: create its settings folder (as the agent would on first run)
        // so the hooks are there from the first session.
        if let Some(d)=config_dir(home,provider).filter(|d|!d.exists()){let _=std::fs::create_dir_all(&d);}
        match install_one(home,dir,provider,hook){
            Ok(mut v)=>{v["name"]=json!(label(provider));v}
            Err(e)=>json!({"provider":provider,"name":label(provider),"state":"error","changed":false,"error":e.to_string()}),
        }
    }).collect();
    let ok=results.iter().all(|r|r["state"]!="error");
    // Claude usage via the status line wrapper, when Claude Code is monitored and sharing is on.
    let claude=results.iter().any(|r|r["provider"]=="claude-code"&&r["state"]=="installed");
    let usage=if claude&&share_claude_usage(dir){
        match crate::statusline::install(home,dir,hook){Ok(_)=>json!("on"),Err(e)=>json!(e.to_string())}
    }else{json!("off")};
    json!({"ok":ok,"collector":collector,"agents":results,"claudeUsage":usage})
}
fn usage_path(dir:&Path)->std::path::PathBuf{dir.join("usage.json")}
/// "Share Claude usage" (status line wrapper). On by default.
pub fn share_claude_usage(dir:&Path)->bool{
    std::fs::read(usage_path(dir)).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).and_then(|v|v["shareClaudeUsage"].as_bool()).unwrap_or(true)
}
pub fn set_share_claude_usage(home:&Path,dir:&Path,hook:&Path,on:bool)->Result<bool>{
    let mut v=std::fs::read(usage_path(dir)).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).filter(Value::is_object).unwrap_or(json!({}));
    v["shareClaudeUsage"]=json!(on);
    std::fs::write(usage_path(dir),serde_json::to_vec(&v)?)?;
    if on{crate::statusline::install(home,dir,hook)}else{crate::statusline::remove(home,dir)}
}
/// Remove Pygg Sync hook entries from every automatic provider; other settings stay untouched.
pub fn uninstall(home:&Path,dir:&Path)->Value{
    // Restore the user's own status line first (backups are removed with the hooks).
    let _=crate::statusline::remove(home,dir);
    let results:Vec<Value>=AUTO.iter().map(|&(provider,_,name)|{
        match remove_one(home,dir,provider){
            Ok(mut v)=>{v["name"]=json!(name);v}
            Err(e)=>json!({"provider":provider,"name":name,"state":"error","changed":false,"error":e.to_string()}),
        }
    }).collect();
    let ok=results.iter().all(|r|r["state"]!="error");
    json!({"ok":ok,"agents":results})
}
