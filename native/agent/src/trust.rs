//! Phones this PC trusts for end-to-end encryption (docs/51 §3, §5).
//!
//! Kept in `<dir>/e2ee.json` as `{"state": "<json>", "tag": "<hex>"}`. The tag is an HMAC over
//! the exact state text with a key held in the OS vault, so an agent session that can write
//! files in the home folder (a prompt-injected repo) cannot add a phone or clear the
//! "required" flag without being noticed: a bad tag reads as [`Loaded::Tampered`], and remote
//! actions stay off until the user re-checks the list in the desktop app.
use anyhow::{Context,Result,ensure};
use serde::{Deserialize,Serialize};
use std::path::{Path,PathBuf};

pub const MAX_PHONES:usize=10;

#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Phone{pub id:String,pub name:String,pub x25519:String,pub ed25519:String,pub added_at:i64,
    /// The phone's relay login, when this PC created it through its "Add a phone" QR: removing
    /// the phone also signs it out of the relay.
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub viewer_id:Option<String>,
    /// The relay (origin, see [`origin`]) that login belongs to: logins are per relay. Absent in
    /// files written before it was recorded; such a login counts as on no relay (never sent in
    /// `viewers`, never signed out) until the phone pairs again.
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub viewer_origin:Option<String>}
impl Phone{
    /// The phone's relay login on this relay origin, if it has one there.
    pub fn login_on(&self,origin:&str)->Option<&str>{
        let o=self.viewer_origin.as_deref().and_then(self::origin)?;
        (Some(o)==self::origin(origin)).then_some(self.viewer_id.as_deref()).flatten()
    }
    pub fn keys(&self)->Option<pygg_sync_e2ee::PublicKeys>{
        Some(pygg_sync_e2ee::PublicKeys{x25519:hex32(&self.x25519)?,ed25519:hex32(&self.ed25519)?})
    }
    pub fn fingerprint(&self)->String{self.keys().map(|k|pygg_sync_e2ee::fingerprint(&k)).unwrap_or_default()}
}
#[derive(Clone,Debug,Default,Serialize,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct State{
    /// Never goes back; a new epoch (and content key) on phone removal, every 24 h and at start.
    pub epoch:u64,
    /// Set by the first pairing; only an explicit, warned desktop toggle clears it (docs/51 §5).
    pub required:bool,
    pub phones:Vec<Phone>,
}
#[derive(Debug,PartialEq,Eq)]
pub enum Loaded{Missing,Ok(State),Tampered}

/// A relay origin in one canonical form (`https://host[:port]`, lowercase, no default port or
/// trailing slash), so the vault's saved origin and the heartbeat URL compare equal.
pub fn origin(url:&str)->Option<String>{
    let u=reqwest::Url::parse(url).ok()?;
    matches!(u.scheme(),"https"|"http").then(||u.origin().ascii_serialization()).filter(|o|o!="null")
}
pub fn path(dir:&Path)->PathBuf{dir.join("e2ee.json")}
fn message(state_text:&str)->Vec<u8>{pygg_sync_e2ee::frame("pygg-sync trust v1",&[state_text.as_bytes()])}

/// The anchor: SHA-256 of the state text, kept in the OS vault. A trust file that is gone or
/// older than the anchor after this PC paired reads as tampered (deleting or restoring the file
/// must never switch signatures off or bring back a removed phone). Only the agent's real data
/// folder uses the vault; other folders (tests) keep their anchor in memory.
pub(crate) fn anchor_get(dir:&Path,name:&str)->Option<String>{
    if real(dir){return pygg_sync_vault::e2ee_secret(name).ok().flatten().filter(|v|!v.is_empty());}
    TEST_ANCHORS.lock().ok()?.get(&(dir.to_path_buf(),name.to_string())).cloned()
}
pub(crate) fn anchor_set(dir:&Path,name:&str,value:&str)->Result<()>{
    if real(dir){return pygg_sync_vault::set_e2ee_anchor(name,value);}
    TEST_ANCHORS.lock().map_err(|_|anyhow::anyhow!("anchor"))?.insert((dir.to_path_buf(),name.to_string()),value.to_string());Ok(())
}
fn real(dir:&Path)->bool{crate::local::directory().ok().and_then(|d|d.canonicalize().ok())==dir.canonicalize().ok()}
static TEST_ANCHORS:std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<(PathBuf,String),String>>>=std::sync::LazyLock::new(Default::default);
pub(crate) fn digest(text:&str)->String{to_hex(&pygg_sync_e2ee::sha256(text.as_bytes()))}

/// Read-change-write of the trust state by the agent or the desktop app, one at a time.
pub fn locked<T>(dir:&Path,f:impl FnOnce()->Result<T>)->Result<T>{
    let lock=dir.join("e2ee.lock");
    for _ in 0..100{
        match std::fs::OpenOptions::new().write(true).create_new(true).open(&lock){
            Ok(_)=>{let r=f();let _=std::fs::remove_file(&lock);return r;}
            Err(_)=>{
                // A lock left by a crashed process is taken over after 10 s.
                if std::fs::metadata(&lock).and_then(|m|m.modified()).ok().and_then(|t|t.elapsed().ok()).is_some_and(|e|e.as_secs()>=10){let _=std::fs::remove_file(&lock);}
                std::thread::sleep(std::time::Duration::from_millis(30));
            }
        }
    }
    anyhow::bail!("trust state busy")
}

pub fn load(dir:&Path,mac_key:&[u8])->Loaded{
    let anchor=anchor_get(dir,"anchor");
    let Ok(raw)=std::fs::read(path(dir))else{return if anchor.is_some(){Loaded::Tampered}else{Loaded::Missing}};
    let parsed=(||{
        let v:serde_json::Value=serde_json::from_slice(&raw).ok()?;
        let text=v.get("state")?.as_str()?;
        let tag=hex(v.get("tag")?.as_str()?)?;
        if !pygg_sync_e2ee::mac_ok(mac_key,&message(text),&tag){return None;}
        // A valid but older copy put back: refused. A file from before anchors: adopted once.
        match &anchor{Some(a) if *a!=digest(text)=>return None,None=>{anchor_set(dir,"anchor",&digest(text)).ok()?;},_=>{}}
        let s:State=serde_json::from_str(text).ok()?;
        (s.phones.len()<=MAX_PHONES&&s.phones.iter().all(|p|p.keys().is_some())).then_some(s)
    })();
    parsed.map_or(Loaded::Tampered,Loaded::Ok)
}
pub fn save(dir:&Path,mac_key:&[u8],state:&State)->Result<()>{
    ensure!(state.phones.len()<=MAX_PHONES,"too many phones");
    let text=serde_json::to_string(state)?;
    let tag=pygg_sync_e2ee::mac(mac_key,&message(&text));
    let body=serde_json::to_vec(&serde_json::json!({"state":text,"tag":to_hex(&tag)}))?;
    let tmp=dir.join("e2ee.json.tmp");
    std::fs::write(&tmp,body).context("write trust state")?;
    std::fs::rename(&tmp,path(dir)).context("replace trust state")?;
    anchor_set(dir,"anchor",&digest(&text)).context("record trust anchor")
}

pub fn to_hex(b:&[u8])->String{b.iter().map(|x|format!("{x:02x}")).collect()}
pub fn hex(s:&str)->Option<Vec<u8>>{
    if s.len()%2!=0||s.len()>4096{return None;}
    (0..s.len()).step_by(2).map(|i|u8::from_str_radix(s.get(i..i+2)?,16).ok()).collect()
}
pub fn hex32(s:&str)->Option<[u8;32]>{hex(s)?.try_into().ok()}

/// This PC's key pair and the trust MAC key, from the OS vault (created on first use).
/// Safe from the agent and the desktop app at once: creation is serialized by a lock file in the
/// data folder, so both always end up with the same values.
pub fn vault_secrets()->Result<(pygg_sync_e2ee::Keys,Vec<u8>)>{
    let dir=crate::local::directory()?;
    let keys=pygg_sync_vault::ensure_e2ee_secret("keys",&dir,||to_hex(&pygg_sync_e2ee::Keys::generate().to_bytes()[..]))?;
    let trust=pygg_sync_vault::ensure_e2ee_secret("trust",&dir,||to_hex(&pygg_sync_e2ee::random::<32>()))?;
    let keys=pygg_sync_e2ee::Keys::from_bytes(&hex(&keys).context("vault keys")?).map_err(|_|anyhow::anyhow!("vault keys"))?;
    Ok((keys,hex(&trust).context("vault trust key")?))
}
