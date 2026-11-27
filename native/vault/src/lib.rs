//! OS credential store: Windows Credential Manager, the macOS Keychain or the Linux Secret
//! Service. Never fall back to plaintext.
use anyhow::{Result,ensure};
use serde::{Deserialize,Serialize};

#[derive(Serialize,Deserialize,Clone)]
#[serde(deny_unknown_fields)]
pub struct Connection{pub origin:String,pub token:String}
pub fn supported()->bool{cfg!(any(windows,target_os="macos",target_os="linux"))}
pub fn valid_token(token:&str)->bool{token.len()==64&&token.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b))}
#[cfg(any(windows,target_os="macos",target_os="linux"))]
fn entry(account:&str)->Result<keyring::Entry>{Ok(keyring::Entry::new("app.pyggsync.desktop.v1",account)?)}
#[cfg(any(windows,target_os="macos",target_os="linux"))]
fn read(account:&str)->Result<Option<String>>{
    match entry(account)?.get_password(){Ok(v)=>Ok(Some(v)),Err(keyring::Error::NoEntry)=>Ok(None),Err(e)=>Err(e.into())}
}
#[cfg(not(any(windows,target_os="macos",target_os="linux")))]
fn read(_: &str)->Result<Option<String>>{Ok(None)}
#[cfg(any(windows,target_os="macos",target_os="linux"))]
fn write(account:&str,value:&str)->Result<()>{Ok(entry(account)?.set_password(value)?)}
#[cfg(not(any(windows,target_os="macos",target_os="linux")))]
fn write(_: &str,_:&str)->Result<()>{anyhow::bail!("OS vault not enabled on this platform")}
#[cfg(any(windows,target_os="macos",target_os="linux"))]
fn delete(account:&str)->Result<()>{
    match entry(account)?.delete_credential(){Ok(())|Err(keyring::Error::NoEntry)=>Ok(()),Err(e)=>Err(e.into())}
}
#[cfg(not(any(windows,target_os="macos",target_os="linux")))]
fn delete(_: &str)->Result<()>{anyhow::bail!("OS vault not enabled on this platform")}
pub fn connection()->Result<Option<Connection>>{
    read("device-connection")?.map(|raw|->Result<Connection>{
        let c:Connection=serde_json::from_str(&raw)?;
        ensure!(valid_token(&c.token)&&c.origin.len()<=512,"invalid saved connection");Ok(c)
    }).transpose()
}
pub fn collector()->Result<Option<String>>{
    let value=read("local-collector")?;
    ensure!(value.as_deref().is_none_or(valid_token),"invalid collector credential");
    Ok(value)
}
// Caller must hold the existing agent instance lock. Keep collector identity
// stable across relay changes, so already configured hooks keep working.
/// Local collector secret shared by hooks and agent; created once, independent of any relay connection.
pub fn ensure_collector()->Result<String>{
    ensure!(supported(),"OS vault not enabled on this platform");
    if let Some(s)=collector()?{return Ok(s);}
    let s=format!("{}{}",uuid::Uuid::new_v4().simple(),uuid::Uuid::new_v4().simple());
    if let Some(c)=connection()?{ensure!(s!=c.token,"credential collision");}
    write("local-collector",&s)?;Ok(s)
}
pub fn save(connection:&Connection)->Result<()>{
    ensure!(supported()&&valid_token(&connection.token)&&connection.origin.len()<=512,"invalid connection");
    let secret=ensure_collector()?;
    ensure!(secret!=connection.token,"credentials must differ");
    write("device-connection",&serde_json::to_string(connection)?)
}
pub fn forget_connection()->Result<()>{delete("device-connection")}
pub fn forget_collector()->Result<()>{delete("local-collector")}
/// End-to-end encryption secrets (docs/51): "keys" (this PC's X25519|Ed25519, hex) and
/// "trust" (the MAC key protecting ~/.pygg-sync/e2ee.json, hex). Created once, never exported.
/// "anchor" and "rules": SHA-256 of the current trust state and rule list, so a deleted or
/// restored older file is noticed (docs/51 section 10).
fn e2ee_account(name:&str)->Result<String>{ensure!(matches!(name,"keys"|"trust"|"anchor"|"rules"),"unknown e2ee secret");Ok(format!("e2ee-{name}"))}
/// Replace an anchor value (hex).
pub fn set_e2ee_anchor(name:&str,value:&str)->Result<()>{
    ensure!(supported()&&matches!(name,"anchor"|"rules")&&value.len()<=256&&value.bytes().all(|b|b.is_ascii_hexdigit()),"invalid anchor");
    write(&e2ee_account(name)?,value)
}
pub fn e2ee_secret(name:&str)->Result<Option<String>>{
    let value=read(&e2ee_account(name)?)?;
    ensure!(value.as_deref().is_none_or(|v|v.len()<=256&&v.bytes().all(|b|b.is_ascii_hexdigit())),"invalid e2ee secret");
    Ok(value)
}
/// Caller holds the agent instance lock, so two processes never create different values.
pub fn ensure_e2ee_secret(name:&str,make:impl FnOnce()->String)->Result<String>{
    ensure!(supported(),"OS vault not enabled on this platform");
    if let Some(v)=e2ee_secret(name)?{return Ok(v);}
    let v=make();ensure!(v.len()<=256&&v.bytes().all(|b|b.is_ascii_hexdigit()),"invalid e2ee secret");
    write(&e2ee_account(name)?,&v)?;Ok(v)
}
