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
    pub viewer_id:Option<String>}
impl Phone{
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

pub fn path(dir:&Path)->PathBuf{dir.join("e2ee.json")}
fn message(state_text:&str)->Vec<u8>{pygg_sync_e2ee::frame("pygg-sync trust v1",&[state_text.as_bytes()])}

pub fn load(dir:&Path,mac_key:&[u8])->Loaded{
    let Ok(raw)=std::fs::read(path(dir))else{return Loaded::Missing};
    let parsed=(||{
        let v:serde_json::Value=serde_json::from_slice(&raw).ok()?;
        let text=v.get("state")?.as_str()?;
        let tag=hex(v.get("tag")?.as_str()?)?;
        if !pygg_sync_e2ee::mac_ok(mac_key,&message(text),&tag){return None;}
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
    std::fs::rename(&tmp,path(dir)).context("replace trust state")?;Ok(())
}

pub fn to_hex(b:&[u8])->String{b.iter().map(|x|format!("{x:02x}")).collect()}
pub fn hex(s:&str)->Option<Vec<u8>>{
    if s.len()%2!=0||s.len()>4096{return None;}
    (0..s.len()).step_by(2).map(|i|u8::from_str_radix(s.get(i..i+2)?,16).ok()).collect()
}
pub fn hex32(s:&str)->Option<[u8;32]>{hex(s)?.try_into().ok()}

/// This PC's key pair and the trust MAC key, from the OS vault (created on first use).
/// The caller holds the agent instance lock.
pub fn vault_secrets()->Result<(pygg_sync_e2ee::Keys,Vec<u8>)>{
    let keys=pygg_sync_vault::ensure_e2ee_secret("keys",||to_hex(&pygg_sync_e2ee::Keys::generate().to_bytes()[..]))?;
    let trust=pygg_sync_vault::ensure_e2ee_secret("trust",||to_hex(&pygg_sync_e2ee::random::<32>()))?;
    let keys=pygg_sync_e2ee::Keys::from_bytes(&hex(&keys).context("vault keys")?).map_err(|_|anyhow::anyhow!("vault keys"))?;
    Ok((keys,hex(&trust).context("vault trust key")?))
}
