//! Claude usage (5-hour and 7-day limits) read with the Claude Code sign-in on this PC, so it works
//! when Claude Code runs in the desktop app, where the status line never runs.
//! The token is read from `~/.claude/.credentials.json`, sent only to api.anthropic.com, and never
//! stored or refreshed: refreshing would rotate it under Claude Code. An expired token skips the read.
use crate::quota::{Quota,Window};
use anyhow::{Context,Result,ensure};
use serde_json::Value;
use std::{path::Path,time::Duration};

const USAGE_URL:&str="https://api.anthropic.com/api/oauth/usage";

/// The access token, when present and not about to expire.
pub fn token(home:&Path,now:i64)->Option<String>{
    let bytes=std::fs::read(home.join(".claude").join(".credentials.json")).ok()?;
    if bytes.len()>64*1024{return None;}
    let v:Value=serde_json::from_slice(&bytes).ok()?;
    let o=v.get("claudeAiOauth")?;
    let expires=o.get("expiresAt").and_then(Value::as_i64)?;
    if expires<=now+60_000{return None;}
    o.get("accessToken").and_then(Value::as_str).filter(|t|!t.is_empty()&&t.len()<=4096&&!t.chars().any(char::is_control)).map(str::to_string)
}

/// Anthropic's usage response → the same quota shape the status line produces.
pub fn normalize(v:&Value,now:i64)->Result<Quota>{
    let mut windows=vec![];
    for (slot,minutes) in [("five_hour",300u32),("seven_day",10080)]{
        let Some(w)=v.get(slot).filter(|w|w.is_object())else{continue};
        let Some(used)=w.get("utilization").and_then(Value::as_f64).filter(|u|u.is_finite()&&*u>=0.0)else{continue};
        let resets_at=w.get("resets_at").and_then(Value::as_str)
            .and_then(|s|chrono::DateTime::parse_from_rfc3339(s).ok()).map(|d|d.timestamp());
        windows.push(Window{slot:slot.into(),used_percent:(used.round() as u32).min(1000),window_minutes:Some(minutes),resets_at});
    }
    let q=Quota{provider:"claude-code".into(),observed_at:now,ordinary_usage_allowed:None,windows};
    ensure!(q.valid(now),"unsupported usage response");
    Ok(q)
}

pub async fn probe(home:&Path,now:i64)->Result<Quota>{
    let token=token(home,now).context("no current Claude sign-in")?;
    let client=reqwest::Client::builder().user_agent(concat!("pygg-sync-agent/",env!("CARGO_PKG_VERSION"))).timeout(Duration::from_secs(10)).build()?;
    let response=client.get(USAGE_URL).bearer_auth(token).header("anthropic-beta","oauth-2025-04-20").send().await?;
    ensure!(response.status().is_success(),"usage read refused");
    let bytes=response.bytes().await?;
    ensure!(bytes.len()<=256*1024,"usage response too large");
    normalize(&serde_json::from_slice(&bytes)?,now)
}
