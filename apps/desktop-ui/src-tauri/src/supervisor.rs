//! Own only the child started by this desktop process. No PID-based killing.
use std::{io, path::{Path,PathBuf},process::{Child,Command,Stdio},sync::Mutex,time::{Duration,Instant}};
use serde_json::{json,Value};
use tauri::{AppHandle,Manager};
use pygg_sync_agent::local;

#[derive(Default)]
pub struct Supervisor{inner:Mutex<Inner>}
#[derive(Default)]
struct Inner{child:Option<Child>,last_exit:Option<i32>,
    /// Started by this window and not stopped on purpose: restart it if it exits (crash or kill).
    wanted:bool,restarts:Vec<Instant>}
pub fn binary(app:&AppHandle,name:&str)->Option<PathBuf>{
    let file=format!("{name}{}",std::env::consts::EXE_SUFFIX);
    // Installer resources and executable siblings are trusted installation locations.
    let mut candidates=Vec::new();
    if let Ok(dir)=app.path().resource_dir(){candidates.push(dir.join("runtime").join(&file));}
    if let Ok(exe)=std::env::current_exe(){if let Some(dir)=exe.parent(){candidates.push(dir.join(&file));}}
    #[cfg(debug_assertions)]
    candidates.push(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../native/target/release").join(&file));
    candidates.into_iter().find(|p|p.is_absolute()&&p.is_file())
}
/// An update that aborted after moving a runtime program aside (`<name>.old`) leaves it
/// missing: put the old copy back so monitoring and the agent keep working until the next update.
pub fn restore_runtime(app:&AppHandle){
    let Ok(dir)=app.path().resource_dir().map(|d|d.join("runtime"))else{return};
    for name in ["pygg-sync-agent","pygg-sync-hook"]{
        let file=dir.join(format!("{name}{}",std::env::consts::EXE_SUFFIX));
        let old=dir.join(format!("{name}{}.old",std::env::consts::EXE_SUFFIX));
        if !file.exists()&&old.is_file(){let _=std::fs::rename(&old,&file);}
    }
}
fn refresh(state:&mut Inner)->io::Result<()>{
    if let Some(child)=state.child.as_mut(){
        if let Some(status)=child.try_wait()?{state.last_exit=status.code();state.child=None;}
    }
    Ok(())
}
impl Supervisor{
    pub fn status(&self,app:&AppHandle)->Result<Value,String>{
        let mut state=self.inner.lock().map_err(|_|"Supervisor unavailable")?;
        refresh(&mut state).map_err(|_|"Unable to inspect owned process")?;
        // Any agent (this window, CLI or sign-in) holds the shared instance lock while it runs.
        let running=state.child.is_some()||local::directory().ok().is_some_and(|d|local::acquire_lock(&d).is_err());
        Ok(json!({"running":running,"ownedRunning":state.child.is_some(),"binaryAvailable":binary(app,"pygg-sync-agent").is_some(),"lastExitCode":state.last_exit}))
    }
    pub fn start(&self,app:&AppHandle)->Result<Value,String>{
        let mut state=self.inner.lock().map_err(|_|"Supervisor unavailable")?;
        refresh(&mut state).map_err(|_|"Unable to inspect owned process")?;
        if state.child.is_some(){return Err("Agent already started by this window.".into());}
        let path=binary(app,"pygg-sync-agent").ok_or("Agent program is missing. Reinstall Pygg Sync.")?;
        // The agent resolves credentials itself: explicit environment (development), else the OS vault, else
        // local-only monitoring. A connection saved later is picked up without a restart.
        if local::acquire_lock(&local::directory().map_err(|_|"Local data directory unavailable")?).is_err(){
            return Err("Another Pygg Sync agent is already running (started by the CLI or at sign-in).".into());
        }
        let mut cmd=Command::new(path);
        cmd.args(["--background","--parent-stdin"]).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
        #[cfg(windows)]{use std::os::windows::process::CommandExt;cmd.creation_flags(0x08000000);}
        let child=cmd.spawn().map_err(|_|"Unable to start native agent.")?;
        state.child=Some(child);state.last_exit=None;state.wanted=true;
        Ok(json!({"ownedRunning":true,"binaryAvailable":true,"lastExitCode":null}))
    }
    pub fn stop(&self)->Result<(),String>{
        let mut state=self.inner.lock().map_err(|_|"Supervisor unavailable")?;
        refresh(&mut state).map_err(|_|"Unable to inspect owned process")?;
        if let Some(child)=state.child.as_mut(){
            // EOF requests graceful shutdown; the child also exits on parent crash.
            drop(child.stdin.take());
            let until=Instant::now()+Duration::from_secs(10);
            loop{
                match child.try_wait(){
                    Ok(Some(_))=>break,
                    Ok(None) if Instant::now()<until=>std::thread::sleep(Duration::from_millis(100)),
                    _=>{child.kill().map_err(|_|"Unable to stop owned process")?;child.wait().map_err(|_|"Unable to reap owned process")?;break;}
                }
            }
        }
        state.child=None;state.wanted=false;Ok(())
    }
    /// Called every few seconds: an agent this window started that exited on its own is started
    /// again, at most 5 times in 10 minutes (a crash loop then stays stopped and shows as stopped).
    pub fn keep_alive(&self,app:&AppHandle){
        let restart={
            let Ok(mut state)=self.inner.lock()else{return};
            if refresh(&mut state).is_err()||!state.wanted||state.child.is_some(){return}
            state.restarts.retain(|t|t.elapsed()<Duration::from_secs(600));
            if state.restarts.len()>=5{state.wanted=false;return}
            state.restarts.push(Instant::now());true
        };
        if restart{let _=self.start(app);}
    }
}
