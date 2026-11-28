//! One-click setup commands. All real work lives in `pygg_sync_agent::installer` (shared with the CLI).
use pygg_sync_agent::{connect,installer,local};
use serde_json::{json,Value};
use tauri::{AppHandle,Manager,State};
use tauri_plugin_autostart::ManagerExt;
use crate::supervisor::{self,Supervisor};

type Reply=Result<Value,String>;

pub fn hook(app:&AppHandle)->Option<std::path::PathBuf>{supervisor::binary(app,"pygg-sync-hook").map(|p|installer::plain_path(&p))}
fn home()->Result<std::path::PathBuf,String>{dirs::home_dir().ok_or_else(||"Home folder unavailable".to_string())}
fn startup_supported()->bool{cfg!(all(windows,not(debug_assertions)))}

#[tauri::command]
pub async fn setup_status(app:AppHandle)->Reply{
    tauri::async_runtime::spawn_blocking(move||{
        let mut v=installer::status(&home()?,hook(&app).as_deref());
        v["agent"]=app.state::<Supervisor>().status(&app)?;
        v["connection"]=match pygg_sync_vault::connection(){Ok(Some(c))=>json!({"origin":c.origin}),Ok(None)=>Value::Null,Err(_)=>json!({"error":"Credential store unavailable"})};
        v["startup"]=json!({"supported":startup_supported(),"enabled":startup_supported()&&app.autolaunch().is_enabled().unwrap_or(false)});
        v["runtimeReady"]=json!(hook(&app).is_some());
        Ok(v)
    }).await.map_err(|_|"Status unavailable".to_string())?
}

/// Install = hooks for detected agents + collector secret + sign-in startup + start the agent.
#[tauri::command]
pub async fn setup_install(app:AppHandle)->Reply{
    tauri::async_runtime::spawn_blocking(move||{
        let hook=hook(&app).ok_or("Pygg Sync's hook program is missing. Reinstall the app.")?;
        let dir=local::directory().map_err(|_|"Local data folder unavailable")?;
        let mut v=installer::install(&home()?,&dir,&hook);
        v["startup"]=if startup_supported(){json!(app.autolaunch().enable().is_ok())}else{json!(false)};
        let supervisor=app.state::<Supervisor>();
        let running=supervisor.status(&app)?["running"]==true;
        v["agentStarted"]=if running{json!(true)}else{match supervisor.start(&app){Ok(_)=>json!(true),Err(e)=>json!(e)}};
        Ok(v)
    }).await.map_err(|_|"Install failed".to_string())?
}

#[tauri::command]
pub async fn setup_uninstall(app:AppHandle,forget:bool)->Reply{
    tauri::async_runtime::spawn_blocking(move||{
        let _=app.state::<Supervisor>().stop();
        // An agent this app did not start (sign-in autostart, the CLI) would keep running with the
        // old collector secret and keep reporting; stop every one.
        #[cfg(windows)]{
            use std::os::windows::process::CommandExt;
            let _=std::process::Command::new("taskkill").args(["/F","/IM","pygg-sync-agent.exe"]).creation_flags(0x08000000).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
        }
        if startup_supported(){let _=app.autolaunch().disable();}
        let dir=local::directory().map_err(|_|"Local data folder unavailable")?;
        let mut v=installer::uninstall(&home()?,&dir);
        if forget{let _=pygg_sync_vault::forget_connection();let _=pygg_sync_vault::forget_collector();}
        v["credentialsForgotten"]=json!(forget);
        Ok(v)
    }).await.map_err(|_|"Uninstall failed".to_string())?
}

/// Paste a one-time PC connection code from the relay administrator.
#[tauri::command]
pub async fn connect_code(code:String,serial:State<'_,crate::SetupState>)->Reply{
    let _guard=serial.serial.lock().await;
    let parsed=connect::parse(&code).map_err(|e|e.to_string())?;
    let dir=local::directory().map_err(|_|"Local data folder unavailable")?;
    let device=local::device_id(&dir).map_err(|_|"Device identity unavailable")?;
    let origin=connect::claim(&parsed,&device).await.map_err(|e|e.to_string())?;
    Ok(json!({"origin":origin}))
}

/// Disconnect: first ask the relay to delete this PC's login (DELETE /v1/devices/self), so a new
/// code works later without the relay's administrator; then forget the token here whatever the
/// answer (an older relay without that route, offline, or an already deleted login).
#[tauri::command]
pub async fn disconnect()->Reply{
    if let Ok(Some(c))=pygg_sync_vault::connection(){
        if let (Ok(mut url),Ok(client))=(pygg_sync_agent::relay::remote_endpoint(&c.origin),pygg_sync_agent::relay::client()){
            url.set_path("/v1/devices/self");
            let _=client.delete(url).bearer_auth(&c.token).timeout(std::time::Duration::from_secs(5)).send().await;
        }
    }
    pygg_sync_vault::forget_connection().map_err(|_|"Unable to remove the saved connection")?;
    Ok(json!(null))
}
