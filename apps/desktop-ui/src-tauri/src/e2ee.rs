//! End-to-end pairing in the desktop process (docs/51 §3). The QR, the relay mailbox check and
//! the user's Add click all happen here, never behind the local collector API.
use pygg_sync_agent::pairing::Desktop;
use serde_json::{json,Value};
use std::sync::{Arc,Mutex};
use tauri::State;
type Reply=Result<Value,String>;
#[derive(Default)]
pub struct E2ee(Mutex<Option<Arc<Desktop>>>);
fn now()->i64{std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d|d.as_millis() as i64).unwrap_or(0)}
fn desktop(state:&State<'_,E2ee>)->Result<Arc<Desktop>,String>{
    let mut slot=state.0.lock().map_err(|_|"busy")?;
    if let Some(d)=slot.as_ref(){return Ok(d.clone());}
    let dir=pygg_sync_agent::local::directory().map_err(|_|"Pygg Sync data folder unavailable.")?;
    let d=Arc::new(Desktop::open(&dir).map_err(|_|"End-to-end keys unavailable: the Windows credential store could not be used.")?);
    *slot=Some(d.clone());Ok(d)
}
#[tauri::command]
pub fn e2ee_status(state:State<'_,E2ee>)->Reply{Ok(desktop(&state)?.status(now()))}
#[tauri::command]
pub async fn e2ee_offer(state:State<'_,E2ee>)->Reply{let d=desktop(&state)?;let (qr,relay)=d.offer(now()).await;Ok(json!({"qr":qr,"relay":relay}))}
#[tauri::command]
pub async fn e2ee_poll(state:State<'_,E2ee>)->Reply{
    let d=desktop(&state)?;
    let (waiting,refused)=d.poll(now()).await.map_err(|e|e.to_string())?;
    Ok(json!({"waiting":waiting,"refused":refused,"status":d.status(now())}))
}
#[tauri::command]
pub fn e2ee_confirm(state:State<'_,E2ee>,id:String,accept:bool)->Reply{
    let d=desktop(&state)?;d.confirm(&id,accept,now()).map_err(|e|e.to_string())?;Ok(d.status(now()))
}
#[tauri::command]
pub async fn e2ee_forget(state:State<'_,E2ee>,id:String)->Reply{
    let d=desktop(&state)?;let signed_out=d.forget(&id).await.map_err(|e|e.to_string())?;
    let mut s=d.status(now());s["signedOut"]=json!(signed_out);Ok(s)
}
#[tauri::command]
pub fn e2ee_reset(state:State<'_,E2ee>)->Reply{
    let d=desktop(&state)?;d.reset().map_err(|e|e.to_string())?;Ok(d.status(now()))
}

/// "Always allow" rules the phone saved for a project (native/agent/src/rules.rs), for review and removal.
fn rules_key()->Result<(std::path::PathBuf,Vec<u8>),String>{
    let dir=pygg_sync_agent::local::directory().map_err(|_|"Pygg Sync data folder unavailable.")?;
    let (_,key)=pygg_sync_agent::trust::vault_secrets().map_err(|_|"The Windows credential store could not be used.")?;
    Ok((dir,key))
}
#[tauri::command]
pub fn rules_list()->Reply{
    let (dir,key)=rules_key()?;
    let (rules,tampered)=pygg_sync_agent::rules::load(&dir,&key);
    Ok(json!({"rules":rules,"tampered":tampered}))
}
#[tauri::command]
pub fn rules_remove(id:String)->Reply{
    let (dir,key)=rules_key()?;
    pygg_sync_agent::rules::remove(&dir,&key,&id).map_err(|e|e.to_string())?;
    rules_list()
}
