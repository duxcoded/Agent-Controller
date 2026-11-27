//! Claude Code usage (FR-06) from the documented status line input: `rate_limits.five_hour` and
//! `rate_limits.seven_day` (Pro/Max). Claude Code has one status line command, so Pygg Sync wraps
//! the user's existing one: the input is copied to `pygg-sync-hook statusline` (which forwards the
//! numbers to the local agent and prints nothing) and then piped to the original command, whose
//! output is shown unchanged. Without an original command, the hook prints `5h 34% · 7d 12%`.
//!
//! Fail-open: the wrapper runs in Claude Code's shell (bash), the hook always exits 0 and the
//! original command runs regardless. Uninstall/off restores the exact previous `statusLine`.
use anyhow::{Context,Result};
use serde_json::{json,Value};
use std::path::{Path,PathBuf};

fn saved_path(dir:&Path)->PathBuf{dir.join("statusline.json")}
fn quote(hook:&Path)->Result<String>{
    let p=crate::installer::plain_path(hook);
    let text=p.to_str().context("non UTF-8 path")?.replace('\\',"/");
    anyhow::ensure!(!text.contains('\'')&&!text.chars().any(char::is_control),"unsupported hook path");
    Ok(format!("'{text}'"))
}
/// The wrapper command for a given original status line command (if any).
pub fn wrapper(hook:&Path,original:Option<&str>)->Result<String>{
    let h=quote(hook)?;
    Ok(match original{
        Some(cmd)=>format!("INPUT=$(cat); printf '%s' \"$INPUT\" | {h} statusline >/dev/null 2>&1; printf '%s' \"$INPUT\" | {{ {cmd}\n}}"),
        None=>format!("{h} statusline --print || true"),
    })
}
fn ours(v:&Value)->bool{v["command"].as_str().is_some_and(crate::managed_hooks::ours)}

/// Install or refresh the wrapper. The previous `statusLine` is remembered once, on first wrap.
pub fn install(home:&Path,dir:&Path,hook:&Path)->Result<bool>{
    crate::managed_hooks::edit_claude_settings(home,|settings|{
        let current=settings.get("statusLine").cloned();
        let original=if current.as_ref().is_some_and(ours){
            // Already wrapped: keep what we saved.
            std::fs::read(saved_path(dir)).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).unwrap_or(Value::Null)
        }else{
            let o=current.clone().unwrap_or(Value::Null);
            std::fs::write(saved_path(dir),serde_json::to_vec_pretty(&o)?)?;o
        };
        let original_cmd=original.get("type").and_then(Value::as_str).filter(|t|*t=="command").and_then(|_|original["command"].as_str());
        let mut next=json!({"type":"command","command":wrapper(hook,original_cmd)?});
        // Keep the user's other status line options (e.g. padding).
        if let (Some(o),Some(n))=(original.as_object(),next.as_object_mut()){for (k,v) in o{if k!="type"&&k!="command"{n.insert(k.clone(),v.clone());}}}
        if current.as_ref()==Some(&next){return Ok(false);}
        settings.insert("statusLine".into(),next);Ok(true)
    })
}
/// Restore the exact previous `statusLine` (or remove ours if there was none).
pub fn remove(home:&Path,dir:&Path)->Result<bool>{
    let saved=std::fs::read(saved_path(dir)).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok());
    let changed=crate::managed_hooks::edit_claude_settings(home,|settings|{
        if !settings.get("statusLine").is_some_and(ours){return Ok(false);}
        match &saved{Some(v) if !v.is_null()=>{settings.insert("statusLine".into(),v.clone());}_=>{settings.remove("statusLine");}}
        Ok(true)
    })?;
    let _=std::fs::remove_file(saved_path(dir));
    Ok(changed)
}
pub fn installed(home:&Path)->bool{
    std::fs::read(home.join(".claude").join("settings.json")).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).is_some_and(|v|v.get("statusLine").is_some_and(ours))
}
