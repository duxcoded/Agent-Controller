//! `pygg-sync` — install and run the Pygg Sync agent without the desktop app.
//!
//!   pygg-sync install            hooks for detected agents + background agent + sign-in startup
//!   pygg-sync connect <code>     connect this PC to your relay with a one-time code
//!   pygg-sync status             what is monitored, agent and relay state
//!   pygg-sync start | stop       run or stop the background agent
//!   pygg-sync disconnect         forget the relay connection (monitoring stays local)
//!   pygg-sync uninstall [--forget]  remove our hooks and startup entry (and saved credentials)
//!   pygg-sync doctor             local diagnostics (JSON)
//!   pygg-sync ssh-proof <nonce> <fp>  sign a phone's SSH host-link challenge (used by the app)
//!
//! Add `--json` for machine-readable output. Monitoring is fail-open: if Pygg Sync is stopped,
//! uninstalled or offline, Claude Code and Cursor keep working normally.
use anyhow::{Context,Result,bail};
use pygg_sync_agent::{connect,control,installer,local};
use serde_json::{json,Value};
use std::{fs,path::PathBuf,process::{Command,Stdio}};

const EXE:&str=std::env::consts::EXE_SUFFIX;
const RUN_KEY:&str=r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_VALUE:&str="PyggSyncAgent";

fn main(){
    let args:Vec<String>=std::env::args().skip(1).collect();
    let json_out=args.iter().any(|a|a=="--json");
    let rest:Vec<&str>=args.iter().map(String::as_str).filter(|a|*a!="--json").collect();
    let runtime=tokio::runtime::Runtime::new().expect("runtime");
    match runtime.block_on(run(&rest)){
        Ok(v)=>{if json_out{println!("{}",serde_json::to_string_pretty(&v).unwrap_or_default());}else{print_human(&rest,&v);}}
        Err(e)=>{
            if json_out{println!("{}",json!({"ok":false,"error":e.to_string()}));}else{eprintln!("pygg-sync: {e}");}
            std::process::exit(1);
        }
    }
}
fn home()->Result<PathBuf>{dirs::home_dir().context("home directory unavailable")}
/// Runtime installed by the desktop app (`%LOCALAPPDATA%\Pygg Sync\runtime`), if present.
/// The CLI then reuses it instead of installing a second copy.
fn app_runtime()->Option<PathBuf>{
    if !cfg!(windows){return None;}
    let dir=dirs::data_local_dir()?.join("Pygg Sync").join("runtime");
    (dir.join(format!("pygg-sync-hook{EXE}")).is_file()&&dir.join(format!("pygg-sync-agent{EXE}")).is_file()).then_some(dir)
}
/// Stable runtime location the hooks and startup entry point to (not inside node_modules).
fn runtime_dir()->Result<PathBuf>{match app_runtime(){Some(d)=>Ok(d),None=>Ok(local::directory()?.join("bin"))}}
fn bin(name:&str)->Result<PathBuf>{Ok(runtime_dir()?.join(format!("{name}{EXE}")))}

async fn run(args:&[&str])->Result<Value>{
    match args{
        []|["help"]|["--help"]|["-h"]=>Ok(json!({"help":true})),
        ["--version"]|["version"]=>Ok(json!({"version":env!("CARGO_PKG_VERSION")})),
        ["install"]=>install(),
        ["status"]=>status(),
        ["connect",code]=>{
            let parsed=connect::parse(code)?;
            let dir=local::directory()?;let device=local::device_id(&dir)?;
            let origin=connect::claim(&parsed,&device).await?;
            Ok(json!({"ok":true,"connected":origin,"note":"The running agent picks this up within 30 seconds."}))
        }
        ["disconnect"]=>{pygg_sync_vault::forget_connection()?;Ok(json!({"ok":true,"connected":null}))}
        ["start"]=>start().map(|started|json!({"ok":true,"started":started})),
        ["stop"]=>stop().map(|stopped|json!({"ok":true,"stopped":stopped})),
        ["uninstall",flags@..]=>uninstall(flags.contains(&"--forget")),
        ["doctor"]=>Ok(pygg_sync_agent::doctor::run().await),
        // Remote control: the phone may run Claude Code here, only in folders listed below.
        // Remote desktop, internal trial (docs/remote-desktop/10 §6).
        ["desk",rest@..]=>pygg_sync_agent::desk::command(&local::directory()?,rest),
        ["remote","on"]=>Ok(json!({"remoteControl":control::set_enabled(&local::directory()?,true)?.enabled})),
        ["remote","off"]=>Ok(json!({"remoteControl":control::set_enabled(&local::directory()?,false)?.enabled})),
        ["remote","any",on@("on"|"off")]=>{let c=control::set_continue_any(&local::directory()?,*on=="on")?;Ok(json!({"remoteControl":c.enabled,"continueAny":c.continue_any,"workspaces":c.workspaces,"claude":control::find_claude()}))}
        ["conversations"]|["conversations","status"]=>Ok(json!({"shareConversations":pygg_sync_agent::conversation::sharing(&local::directory()?)})),
        ["conversations",on@("on"|"off")]=>{pygg_sync_agent::conversation::set_sharing(&local::directory()?,*on=="on")?;Ok(json!({"shareConversations":*on=="on"}))}
        ["remote"]|["remote","status"]|["workspace","list"]=>{let c=control::load(&local::directory()?);Ok(json!({"remoteControl":c.enabled,"continueAny":c.continue_any,"workspaces":c.workspaces,"claude":control::find_claude()}))}
        ["workspace","add",path,rest@..]=>{
            let name=match rest{["--name",n]=>Some(*n),[]=>None,_=>bail!("usage: pygg-sync workspace add <path> [--name NAME]")};
            let w=control::add_workspace(&local::directory()?,std::path::Path::new(path),name)?;Ok(json!({"added":w}))
        }
        ["projects"]|["projects","status"]=>Ok(json!({"shareProjects":pygg_sync_agent::projects::sharing(&local::directory()?)})),
        ["projects",on@("on"|"off")]=>{pygg_sync_agent::projects::set_sharing(&local::directory()?,*on=="on")?;Ok(json!({"shareProjects":*on=="on"}))}
        ["usage"]|["usage","status"]=>Ok(json!({"shareClaudeUsage":installer::share_claude_usage(&local::directory()?),"statusLine":pygg_sync_agent::statusline::installed(&home()?)})),
        ["usage",on@("on"|"off")]=>{
            installer::set_share_claude_usage(&home()?,&local::directory()?,&bin("pygg-sync-hook")?,*on=="on")?;
            Ok(json!({"shareClaudeUsage":*on=="on"}))
        }
        // Phone check that this SSH host is the paired PC (docs/ssh/02-adr-host-pc-binding.md).
        ["ssh-proof",nonce,fingerprint]=>pygg_sync_agent::ssh_proof::prove(nonce,fingerprint),
        ["workspace","remove",id]=>Ok(json!({"removed":control::remove_workspace(&local::directory()?,id)?})),
        _=>bail!("unknown command; run `pygg-sync help`"),
    }
}

/// Copy the agent and hook shipped next to this CLI into the stable runtime directory.
fn stage_runtime()->Result<()>{
    if app_runtime().is_some(){return Ok(());} // owned and updated by the desktop installer
    let here=std::env::current_exe()?.parent().context("no executable directory")?.to_path_buf();
    let target=runtime_dir()?;fs::create_dir_all(&target)?;
    for name in ["pygg-sync-agent","pygg-sync-hook"]{
        let src=here.join(format!("{name}{EXE}"));let dst=target.join(format!("{name}{EXE}"));
        if src==dst{continue;}
        if !src.is_file(){
            if dst.is_file(){continue;}
            bail!("{name}{EXE} not found next to pygg-sync; reinstall the package");
        }
        let same=fs::read(&src).ok().zip(fs::read(&dst).ok()).is_some_and(|(a,b)|a==b);
        if !same{fs::copy(&src,&dst).with_context(||format!("cannot update {}; stop the agent first",dst.display()))?;}
    }
    Ok(())
}
fn install()->Result<Value>{
    let was_running=agent_running()?;
    if was_running{stop()?;}
    stage_runtime()?;
    let home=home()?;let dir=local::directory()?;
    let result=installer::install(&home,&dir,&bin("pygg-sync-hook")?);
    // With the desktop app installed, sign-in startup is the app's own setting.
    let startup=if app_runtime().is_some(){json!("managed by the Pygg Sync app")}else{set_startup(true).map(|_|json!(true)).unwrap_or_else(|e|json!(e.to_string()))};
    let started=start().map(|s|json!(s)).unwrap_or_else(|e|json!(e.to_string()));
    let mut v=result;v["startup"]=startup;v["agentStarted"]=started;Ok(v)
}
fn uninstall(forget:bool)->Result<Value>{
    let stopped=stop().unwrap_or(false);
    let home=home()?;let dir=local::directory()?;
    let mut v=installer::uninstall(&home,&dir);
    let _=set_startup(false);
    if forget{let _=pygg_sync_vault::forget_connection();let _=pygg_sync_vault::forget_collector();}
    v["agentStopped"]=json!(stopped);v["credentialsForgotten"]=json!(forget);Ok(v)
}
fn status()->Result<Value>{
    let home=home()?;
    let hook=bin("pygg-sync-hook")?;
    let mut v=installer::status(&home,Some(&hook));
    v["agentRunning"]=json!(agent_running()?);
    v["connection"]=match pygg_sync_vault::connection(){Ok(Some(c))=>json!(c.origin),_=>Value::Null};
    v["startup"]=json!(startup_enabled());
    v["runtime"]=json!(runtime_dir()?.to_string_lossy());
    v["desktopApp"]=json!(app_runtime().is_some());
    Ok(v)
}
/// The agent holds an exclusive SQLite lock while it runs.
fn agent_running()->Result<bool>{Ok(local::acquire_lock(&local::directory()?).is_err())}
fn pid_file()->Result<PathBuf>{Ok(local::directory()?.join("agent.pid"))}
fn start()->Result<bool>{
    if agent_running()?{return Ok(false);}
    let exe=bin("pygg-sync-agent")?;
    if !exe.is_file(){bail!("agent not installed; run `pygg-sync install`");}
    let mut cmd=Command::new(&exe);
    cmd.arg("--background").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(windows)]{use std::os::windows::process::CommandExt;cmd.creation_flags(0x08000000|0x00000008|0x00000200);} // no window, detached, own process group
    let child=cmd.spawn().context("unable to start agent")?;
    fs::write(pid_file()?,child.id().to_string())?;
    Ok(true)
}
/// Stops only the agent this CLI started (PID file + matching executable name).
fn stop()->Result<bool>{
    let Ok(raw)=fs::read_to_string(pid_file()?)else{return Ok(false)};
    let pid:u32=raw.trim().parse().context("invalid pid file")?;
    let stopped=if cfg!(windows){
        let list=Command::new("tasklist").args(["/FI",&format!("PID eq {pid}"),"/FO","CSV","/NH"]).output()?;
        let ours=String::from_utf8_lossy(&list.stdout).to_ascii_lowercase().contains("pygg-sync-agent");
        ours&&Command::new("taskkill").args(["/PID",&pid.to_string(),"/F"]).stdout(Stdio::null()).stderr(Stdio::null()).status()?.success()
    }else{
        Command::new("kill").arg(pid.to_string()).status()?.success()
    };
    let _=fs::remove_file(pid_file()?);
    if stopped{std::thread::sleep(std::time::Duration::from_millis(500));}
    Ok(stopped)
}
fn set_startup(enable:bool)->Result<()>{
    if !cfg!(windows){bail!("sign-in startup via CLI is Windows-only for now");}
    let status=if enable{
        let exe=bin("pygg-sync-agent")?;
        Command::new("reg").args(["add",RUN_KEY,"/v",RUN_VALUE,"/t","REG_SZ","/d",&format!("\"{}\" --background",exe.display()),"/f"]).stdout(Stdio::null()).stderr(Stdio::null()).status()?
    }else{
        Command::new("reg").args(["delete",RUN_KEY,"/v",RUN_VALUE,"/f"]).stdout(Stdio::null()).stderr(Stdio::null()).status()?
    };
    if enable&&!status.success(){bail!("unable to register sign-in startup");}
    Ok(())
}
fn startup_enabled()->bool{
    let query=|value:&str|Command::new("reg").args(["query",RUN_KEY,"/v",value]).stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s|s.success());
    // The desktop app registers its own sign-in entry (Tauri autostart, named after the product).
    cfg!(windows)&&(query(RUN_VALUE)||(app_runtime().is_some()&&query("Pygg Sync")))
}

fn state_text(s:&str)->&str{
    match s{"installed"=>"monitoring","not_installed"=>"not installed","outdated"=>"needs update (run install)","manual"=>"manual setup (desktop app › Advanced)",
        "not_detected"=>"not found on this PC","error"=>"error",other=>other}
}
fn print_agents(v:&Value){
    for a in v["agents"].as_array().into_iter().flatten(){
        let mark=match a["state"].as_str(){Some("installed")=>"✓",Some("error")=>"✗",_=>"·"};
        let detail=a["error"].as_str().map(|e|format!(" — {e}")).unwrap_or_default();
        if a["detected"]==false&&a["state"]!="installed"{continue;}
        println!("  {mark} {:<15} {}{detail}",a["name"].as_str().unwrap_or("?"),state_text(a["state"].as_str().unwrap_or("?")));
    }
}
fn print_human(args:&[&str],v:&Value){
    match args.first().copied(){
        None|Some("help"|"--help"|"-h")=>println!("{}",HELP),
        Some("--version"|"version")=>println!("pygg-sync {}",v["version"].as_str().unwrap_or("?")),
        Some("install")=>{
            println!("Pygg Sync installed.");print_agents(v);
            if v["startup"]!=true{println!("  ! startup: {}",v["startup"].as_str().unwrap_or("not enabled"));}
            match &v["agentStarted"]{Value::Bool(_)=>println!("  ✓ background agent running"),e=>println!("  ! agent: {}",e.as_str().unwrap_or("not started"))}
            println!("\nNext: connect your phone's relay with `pygg-sync connect <code>`.\nMonitoring is fail-open: if Pygg Sync stops, your AI agents keep working.");
        }
        Some("status")=>{
            println!("Pygg Sync {}",if v["monitoring"]==true{"is monitoring"}else{"is not monitoring yet — run `pygg-sync install`"});
            print_agents(v);
            println!("  agent: {} · startup: {} · relay: {}",if v["agentRunning"]==true{"running"}else{"stopped"},if v["startup"]==true{"on"}else{"off"},v["connection"].as_str().unwrap_or("not connected (local only)"));
        }
        Some("connect")=>println!("Connected to {}. {}",v["connected"].as_str().unwrap_or("?"),v["note"].as_str().unwrap_or("")),
        Some("disconnect")=>println!("Disconnected. Monitoring continues locally."),
        Some("remote"|"workspace") if v.get("remoteControl").is_some()=>{
            println!("Remote control: {}",if v["remoteControl"]==true{"ON — your paired phone can run Claude Code in these folders"}else{"off"});
            if v.get("continueAny").is_some(){println!("Continue any Claude Code session from the phone: {}",if v["continueAny"]==true{"on"}else{"off (only sessions in these folders)"});}
            for w in v["workspaces"].as_array().into_iter().flatten(){println!("  {}  {}  {}",w["id"].as_str().unwrap_or("?"),w["name"].as_str().unwrap_or("?"),w["path"].as_str().unwrap_or("?"));}
            if v["claude"].is_null(){println!("  ! Claude Code CLI not found on PATH or in ~/.local/bin");}
        }
        Some("desk")=>{
            println!("Remote Desktop: {}",if v["remoteDesktop"]==true{"ON"}else{"off"});
            if v["settingsRejected"]==true{println!("  ! desk.json failed its integrity check: treated as off until saved again");}
            for p in v["phones"].as_array().into_iter().flatten(){println!("  {}  {}{}{}{}",p["name"].as_str().unwrap_or("(removed phone)"),p["level"].as_str().unwrap_or("?"),if p["unattended"]==true{", unattended"}else{""},if p["unlock"]==true{", may unlock this PC"}else{""},if p["valid"]==true{""}else{"  (not valid: phone removed or paired again)"});}
        }
        Some("remote")=>println!("Remote control: {}",if v["remoteControl"]==true{"ON"}else{"off"}),
        Some("workspace")=>println!("{}",serde_json::to_string_pretty(v).unwrap_or_default()),
        Some("start")=>println!("{}",if v["started"]==true{"Agent started."}else{"Agent is already running."}),
        Some("stop")=>println!("{}",if v["stopped"]==true{"Agent stopped."}else{"No agent started by pygg-sync was running."}),
        Some("uninstall")=>{println!("Pygg Sync hooks removed; your other settings were kept.");print_agents(v);}
        _=>println!("{}",serde_json::to_string_pretty(v).unwrap_or_default()),
    }
}
const HELP:&str="pygg-sync — monitor Claude Code and Cursor from your phone

Usage:
  pygg-sync install              set up monitoring for detected AI agents (one step)
  pygg-sync connect <code>       connect this PC to your relay with a one-time code
  pygg-sync status               show what is monitored
  pygg-sync start | stop         run or stop the background agent
  pygg-sync disconnect           forget the relay connection
  pygg-sync uninstall [--forget] remove hooks and startup (and saved credentials)
  pygg-sync doctor               diagnostics
  pygg-sync remote on|off|status let the paired phone run Claude Code here (off by default)
  pygg-sync usage on|off|status  share Claude's 5-hour/weekly limits via its status line
  pygg-sync remote any on|off     let the phone continue any Claude Code session, not only these folders
  pygg-sync desk [on|off|allow <phone> view|control|revoke <phone>]  remote desktop (internal trial)
  pygg-sync conversations on|off|status share Claude's last reply, and the chat when opened on the phone
  pygg-sync projects on|off|status share git status and test/build results per project
  pygg-sync workspace add <path> [--name N] | remove <id> | list   folders the phone may use
Options: --json  --version

Monitoring is fail-open: if Pygg Sync stops or is removed, your AI agents keep working.";

