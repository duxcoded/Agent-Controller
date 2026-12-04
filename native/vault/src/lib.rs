//! OS credential store: Windows Credential Manager, the macOS Keychain or the Linux Secret
//! Service. Never fall back to plaintext.
use anyhow::{Result,ensure};
use serde::{Deserialize,Serialize};

#[derive(Serialize,Deserialize,Clone)]
#[serde(deny_unknown_fields)]
pub struct Connection{pub origin:String,pub token:String,
    /// The PC identity the token was issued for (absent in older saves). A different local identity
    /// means the data folder was reset while this login stayed in the vault.
    #[serde(default,skip_serializing_if="Option::is_none",rename="deviceId")]pub device_id:Option<String>}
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
fn e2ee_account(name:&str)->Result<String>{ensure!(matches!(name,"keys"|"trust"|"anchor"|"rules"|"desk"),"unknown e2ee secret");Ok(format!("e2ee-{name}"))}
/// Replace an anchor value (hex).
pub fn set_e2ee_anchor(name:&str,value:&str)->Result<()>{
    ensure!(supported()&&matches!(name,"anchor"|"rules"|"desk")&&value.len()<=256&&value.bytes().all(|b|b.is_ascii_hexdigit()),"invalid anchor");
    write(&e2ee_account(name)?,value)
}
pub fn e2ee_secret(name:&str)->Result<Option<String>>{
    let value=read(&e2ee_account(name)?)?;
    ensure!(value.as_deref().is_none_or(|v|v.len()<=256&&v.bytes().all(|b|b.is_ascii_hexdigit())),"invalid e2ee secret");
    Ok(value)
}
/// Read the secret, or create it once. The agent and the desktop app may both get here first, so
/// creation runs under a lock file in `lock_dir` (the data folder), and whatever the vault holds
/// afterwards is what both use.
pub fn ensure_e2ee_secret(name:&str,lock_dir:&std::path::Path,make:impl FnOnce()->String)->Result<String>{
    ensure!(supported(),"OS vault not enabled on this platform");
    let account=e2ee_account(name)?;
    create_once(&lock_dir.join(format!("{account}.lock")),||e2ee_secret(name),|v|{
        ensure!(v.len()<=256&&v.bytes().all(|b|b.is_ascii_hexdigit()),"invalid e2ee secret");write(&account,v)
    },make)
}
/// Create-if-absent across processes: `read` first; if empty, take `lock` (a file created with
/// create_new, so only one process holds it), read again, write `make()` only if still empty, and
/// return what `read` then gives (never a value that lost a race).
pub fn create_once(lock:&std::path::Path,read:impl Fn()->Result<Option<String>>,write:impl FnOnce(&str)->Result<()>,make:impl FnOnce()->String)->Result<String>{
    if let Some(v)=read()?{return Ok(v);}
    let mut held=false;
    for _ in 0..500{
        match std::fs::OpenOptions::new().write(true).create_new(true).open(lock){
            Ok(_)=>{held=true;break;}
            Err(_)=>{
                if let Some(v)=read()?{return Ok(v);}
                // A lock left by a crashed process is taken over after 10 s.
                if std::fs::metadata(lock).and_then(|m|m.modified()).ok().and_then(|t|t.elapsed().ok()).is_some_and(|e|e.as_secs()>=10){let _=std::fs::remove_file(lock);}
                std::thread::sleep(std::time::Duration::from_millis(30));
            }
        }
    }
    ensure!(held,"vault secret busy");
    let r=(||{
        if let Some(v)=read()?{return Ok(v);}
        write(&make())?;
        read()?.ok_or_else(||anyhow::anyhow!("vault secret not stored"))
    })();
    let _=std::fs::remove_file(lock);r
}
#[cfg(test)]
mod tests{
    use super::*;
    use std::sync::{Arc,Mutex};
    #[test]
    fn concurrent_creators_all_get_the_one_stored_value(){
        let dir=std::env::temp_dir().join(format!("pygg-vault-test-{}",uuid::Uuid::new_v4().simple()));std::fs::create_dir_all(&dir).unwrap();
        let lock=dir.join("e2ee-keys.lock");
        let store:Arc<Mutex<Option<String>>>=Arc::default();let writes=Arc::new(Mutex::new(0));
        let got:Vec<String>=(0..8).map(|i|{let (store,writes,lock)=(store.clone(),writes.clone(),lock.clone());std::thread::spawn(move||{
            create_once(&lock,||{std::thread::sleep(std::time::Duration::from_millis(2));Ok(store.lock().unwrap().clone())},|v|{*writes.lock().unwrap()+=1;std::thread::sleep(std::time::Duration::from_millis(20));*store.lock().unwrap()=Some(v.to_string());Ok(())},||format!("{i:02x}")).unwrap()
        })}).collect::<Vec<_>>().into_iter().map(|h|h.join().unwrap()).collect();
        assert!(got.iter().all(|v|Some(v)==store.lock().unwrap().as_ref()),"{got:?}");
        assert_eq!(*writes.lock().unwrap(),1,"created once");
        assert!(!lock.exists(),"lock released");
        // An existing value is used as is, even while another process holds the lock.
        std::fs::write(&lock,b"").unwrap();
        assert_eq!(create_once(&lock,||Ok(Some("aa".into())),|_|Ok(()),||"bb".into()).unwrap(),"aa");
        let _=std::fs::remove_dir_all(&dir);
    }
}
