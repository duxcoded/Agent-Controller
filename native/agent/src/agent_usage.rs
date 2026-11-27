//! Usage of IDE agents, read from what the IDE itself keeps or calls:
//! - Kiro: the monthly credit figure Kiro caches in its `state.vscdb` (no network, no token).
//! - Cursor: Cursor's own "current period usage" call, with the sign-in Cursor stores in its
//!   `state.vscdb`. The token goes only to api2.cursor.sh, is never stored or refreshed; an
//!   expired token skips the read (Cursor refreshes it while it runs).
//! Both sources are undocumented and may change; a reading that does not parse is dropped.
use crate::quota::{Quota,Window};
use anyhow::{Context,Result,ensure};
use serde_json::Value;
use std::{path::{Path,PathBuf},time::Duration};

/// `<config>/<App>/User/globalStorage/state.vscdb` (Roaming on Windows, Application Support on macOS).
pub fn state_db(app:&str)->Option<PathBuf>{
    dirs::config_dir().map(|d|d.join(app).join("User").join("globalStorage").join("state.vscdb")).filter(|p|p.is_file())
}
fn item(db:&Path,key:&str)->Option<String>{
    let c=rusqlite::Connection::open_with_flags(db,rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY|rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX).ok()?;
    let _=c.busy_timeout(Duration::from_millis(300));
    c.query_row("SELECT value FROM ItemTable WHERE key=?",[key],|r|r.get::<_,String>(0)).ok().filter(|v|v.len()<=256*1024)
}
fn rfc3339(s:&str)->Option<i64>{chrono::DateTime::parse_from_rfc3339(s).ok().map(|d|d.timestamp())}
fn percent(v:f64)->Option<u32>{(v.is_finite()&&v>=0.0).then(||(v.round() as u32).min(1000))}

/// Kiro's cached `kiro.resourceNotifications.usageState` → monthly credits.
pub fn kiro_from(value:&Value,now:i64)->Result<Quota>{
    let state=value.get("kiro.resourceNotifications.usageState").context("no usage state")?;
    let observed_at=state.get("timestamp").and_then(Value::as_i64).context("no timestamp")?.min(now);
    let credit=state.get("usageBreakdowns").and_then(Value::as_array).and_then(|a|a.iter().find(|b|b["type"]=="CREDIT")).context("no credit usage")?;
    let used=credit.get("percentageUsed").and_then(Value::as_f64)
        .or_else(||Some(credit.get("currentUsage")?.as_f64()?/credit.get("usageLimit")?.as_f64().filter(|l|*l>0.0)?*100.0))
        .and_then(percent).context("no percentage")?;
    let resets_at=credit.get("resetDate").and_then(Value::as_str).and_then(rfc3339);
    let q=Quota{provider:"kiro".into(),observed_at,ordinary_usage_allowed:None,windows:vec![Window{slot:"monthly".into(),used_percent:used,window_minutes:None,resets_at}]};
    ensure!(q.valid(now),"unsupported Kiro usage");Ok(q)
}
pub fn kiro(now:i64)->Result<Quota>{
    let db=state_db("Kiro").context("Kiro not used on this PC")?;
    kiro_from(&serde_json::from_str(&item(&db,"kiro.kiroAgent").context("no Kiro usage cached")?)?,now)
}

/// Cursor's access token when it has not expired (JWT `exp`, checked without verifying the signature).
pub fn cursor_token(db:&Path,now:i64)->Option<String>{
    use base64::Engine;
    let token=item(db,"cursorAuth/accessToken")?;
    if token.len()>8192||token.chars().any(char::is_control){return None;}
    let payload=token.split('.').nth(1)?;
    let claims:Value=serde_json::from_slice(&base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')).ok()?).ok()?;
    (claims.get("exp")?.as_i64()?*1000>now+60_000).then_some(token)
}
/// `GetCurrentPeriodUsage` response → the billing cycle's total use.
pub fn cursor_from(v:&Value,now:i64)->Result<Quota>{
    let num=|x:&Value|x.as_i64().or_else(||x.as_str()?.parse().ok());
    let used=v.pointer("/planUsage/totalPercentUsed").and_then(Value::as_f64).and_then(percent).context("no plan usage")?;
    let end=v.get("billingCycleEnd").and_then(num);
    let start=v.get("billingCycleStart").and_then(num);
    let window_minutes=start.zip(end).and_then(|(s,e)|u32::try_from((e-s)/60_000).ok()).filter(|m|(1..=525_600).contains(m));
    let q=Quota{provider:"cursor".into(),observed_at:now,ordinary_usage_allowed:None,windows:vec![Window{slot:"monthly".into(),used_percent:used,window_minutes,resets_at:end.map(|e|e/1000)}]};
    ensure!(q.valid(now),"unsupported Cursor usage");Ok(q)
}
pub async fn cursor(now:i64)->Result<Quota>{
    let db=state_db("Cursor").context("Cursor not used on this PC")?;
    let token=cursor_token(&db,now).context("no current Cursor sign-in")?;
    let client=reqwest::Client::builder().user_agent(concat!("pygg-sync-agent/",env!("CARGO_PKG_VERSION"))).timeout(Duration::from_secs(10)).build()?;
    let r=client.post("https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage")
        .bearer_auth(token).header("Connect-Protocol-Version","1").json(&serde_json::json!({})).send().await?;
    ensure!(r.status().is_success(),"usage read refused");
    let bytes=r.bytes().await?;ensure!(bytes.len()<=256*1024,"usage response too large");
    cursor_from(&serde_json::from_slice(&bytes)?,now)
}
