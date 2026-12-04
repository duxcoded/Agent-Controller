//! Signed, encrypted commands from a trusted phone (docs/51 §4 "Phone → PC", step 3).
//!
//! Wire envelope (relay → PC, JSON):
//! `{deviceId, commandId, type, createdAt, expires, viewer, ct, sig}`
//! - `viewer`: the phone's Ed25519 public key, 64 hex chars (it names a trusted phone).
//! - `ct`: base64url of an HPKE seal to this PC's X25519 key,
//!   info = frame("pygg-sync cmd v1", [deviceId 16, commandId 16, viewer 32]), aad empty.
//!   The plaintext is the inner JSON (below).
//! - `sig`: base64url Ed25519 over frame("pygg-sync cmd-sig v1",
//!   [deviceId 16, commandId 16, type, createdAt i64be, expires i64be, viewer 32, SHA-256(ct bytes)]).
//!
//! Inner JSON: `{commandId, type, createdAt, expires, ...}` plus the type's own fields:
//! the existing command fields (workspaceId, managedId, prompt, taskId, position, projectId,
//! file, sessionKey), or for `decide` `{approvalId, behavior, answers?, approvalDigest}`, or
//! for `away` `{on}`. Only inner values are used; outer ones only have to match.
use crate::trust::{hex,hex32,to_hex,State};
use pygg_sync_e2ee::{frame,hpke,sha256,verify,Keys};
use serde::Deserialize;
use serde_json::{Value,json};
use std::collections::HashMap;
use std::sync::Mutex;

pub const TYPES:&[&str]=&["start","prompt","stop","enqueue","cancel","move","pause","resume","diff","transcript","continue","decide","away","desk.open","desk.close"];
/// Command lifetime the phone may ask for (COMMAND_TTL_MS) plus clock skew.
pub const MAX_LIFETIME_MS:i64=120_000+30_000;
/// How far in this PC's future a command may be created: the phone's own limit (120 s), so a
/// phone whose clock runs ahead is not refused here after the phone accepted it.
pub const SKEW_MS:i64=120_000;
/// Commands created before the agent started (minus this) are refused, so a relay cannot
/// replay an old signed command after a restart (the seen list lives in memory).
const START_GRACE_MS:i64=120_000;

#[derive(Clone,Debug,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Envelope{pub device_id:String,pub command_id:String,#[serde(rename="type")]pub kind:String,
    pub created_at:i64,pub expires:i64,pub viewer:String,pub ct:String,pub sig:String}

#[derive(Debug,PartialEq,Eq)]
pub enum Rejected{Shape,UnknownPhone,Signature,Expired,Replayed,Decrypt,Mismatch,ReplayStore}

#[derive(Clone,Debug)]
pub enum Inner{
    Command(crate::control::Command),
    Decide{approval_id:String,behavior:String,answers:Option<Value>,approval_digest:String,
        /// Always allow: "session" or "project", one of the options this PC offered (rules.rs).
        remember:Option<String>},
    Away{on:bool},
    /// Remote desktop (docs/remote-desktop/10). `viewer` is the phone's Ed25519 key.
    DeskOpen{command_id:String,session_id:String,perm:crate::desk::Level,offer:String,viewer:[u8;32]},
    DeskClose{session_id:String,viewer:[u8;32]},
}
pub struct Opened{pub inner:Inner,pub phone_id:String}

fn uuid16(s:&str)->Option<[u8;16]>{uuid::Uuid::parse_str(s).ok().filter(|u|u.hyphenated().to_string()==s).map(|u|*u.as_bytes())}
fn b64(d:&[u8])->String{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(d)}
fn unb64(s:&str)->Option<Vec<u8>>{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(s).ok()}
fn seal_info(device:&[u8;16],command:&[u8;16],viewer:&[u8;32])->Vec<u8>{frame("pygg-sync cmd v1",&[device,command,viewer])}
fn sig_message(device:&[u8;16],command:&[u8;16],kind:&str,created:i64,expires:i64,viewer:&[u8;32],ct:&[u8])->Vec<u8>{
    frame("pygg-sync cmd-sig v1",&[device,command,kind.as_bytes(),&created.to_be_bytes(),&expires.to_be_bytes(),viewer,&sha256(ct)])
}

/// What the phone hashes for `decide`: exactly the approval it showed (docs/51 §4).
pub fn approval_digest(a:&crate::approvals::Approval)->String{
    let mut fields:Vec<Vec<u8>>=vec![a.approval_id.as_bytes().to_vec(),a.session_key.as_bytes().to_vec(),a.tool.as_bytes().to_vec(),a.summary.as_bytes().to_vec()];
    if let Some(qs)=a.questions.as_ref().and_then(Value::as_array){
        for q in qs{
            let s=|k:&str|q.get(k).and_then(Value::as_str).unwrap_or("").as_bytes().to_vec();
            let multi=if q.get("multiSelect").and_then(Value::as_bool)==Some(true){b"1".to_vec()}else{b"0".to_vec()};
            let mut qf:Vec<Vec<u8>>=vec![s("question"),s("header"),multi];
            for o in q.get("options").and_then(Value::as_array).into_iter().flatten(){
                let os=|k:&str|o.get(k).and_then(Value::as_str).unwrap_or("").as_bytes().to_vec();
                qf.push(frame("pygg-sync option v1",&[&os("label"),&os("description")]));
            }
            let refs:Vec<&[u8]>=qf.iter().map(Vec::as_slice).collect();
            fields.push(frame("pygg-sync question v1",&refs));
        }
    }
    let refs:Vec<&[u8]>=fields.iter().map(Vec::as_slice).collect();
    to_hex(&sha256(&frame("pygg-sync approval v1",&refs)))
}

/// [`seal`] with a fixed HPKE ephemeral key (cross-language vectors only).
#[doc(hidden)]
pub fn seal_with_ephemeral(device:&str,pc_x25519:&[u8;32],phone:&Keys,command_id:&str,kind:&str,created:i64,expires:i64,inner:&Value,ikm_e:&[u8])->Option<(Value,Vec<u8>,Vec<u8>)>{
    let (d,c)=(uuid16(device)?,uuid16(command_id)?);let viewer=phone.public().ed25519;
    let (sk_e,_)=hpke::derive_key_pair(ikm_e);
    let pt=serde_json::to_vec(inner).ok()?;
    let (enc,ctx,_)=hpke::setup_base_s_with(&hpke::public_key(pc_x25519),&seal_info(&d,&c,&viewer),&sk_e).ok()?;
    let ct=[enc.as_slice(),&ctx.seal(0,b"",&pt)].concat();
    let msg=sig_message(&d,&c,kind,created,expires,&viewer,&ct);
    let sig=phone.sign(&msg);
    Some((json!({"deviceId":device,"commandId":command_id,"type":kind,"createdAt":created,"expires":expires,"viewer":to_hex(&viewer),"ct":b64(&ct),"sig":b64(&sig)}),pt,msg))
}
/// The phone's side (reference for the app; used by tests and vectors).
pub fn seal(device:&str,pc_x25519:&[u8;32],phone:&Keys,command_id:&str,kind:&str,created:i64,expires:i64,inner:&Value)->Option<Value>{
    let (d,c)=(uuid16(device)?,uuid16(command_id)?);let viewer=phone.public().ed25519;
    let ct=hpke::seal(pc_x25519,&seal_info(&d,&c,&viewer),b"",serde_json::to_vec(inner).ok()?.as_slice()).ok()?;
    let sig=phone.sign(&sig_message(&d,&c,kind,created,expires,&viewer,&ct));
    Some(json!({"deviceId":device,"commandId":command_id,"type":kind,"createdAt":created,"expires":expires,"viewer":to_hex(&viewer),"ct":b64(&ct),"sig":b64(&sig)}))
}

/// Command ids already acted on until they expire, also across agent restarts (`e2ee-seen.json`),
/// so a relay cannot deliver the same signed command twice around a restart. The flag is false
/// when the file existed but could not be read: remote desktop then refuses to open (round 9).
pub struct Seen(Mutex<HashMap<String,i64>>,Option<std::path::PathBuf>,std::sync::atomic::AtomicBool);
/// In memory only (tests): nothing to fail loading.
impl Default for Seen{fn default()->Self{Seen(Mutex::default(),None,std::sync::atomic::AtomicBool::new(true))}}
impl Seen{
    pub fn persistent(dir:&std::path::Path,now:i64)->Self{
        let path=dir.join("e2ee-seen.json");
        let read:Option<HashMap<String,i64>>=match std::fs::read(&path){
            Err(e) if e.kind()==std::io::ErrorKind::NotFound=>Some(HashMap::new()),
            Err(_)=>None,
            Ok(b)=>Some(b).filter(|b|b.len()<=1<<20).and_then(|b|serde_json::from_slice(&b).ok()),
        };
        let healthy=read.is_some();
        let mut m=read.unwrap_or_default();
        m.retain(|_,e|*e>now);
        Seen(Mutex::new(m),Some(path),std::sync::atomic::AtomicBool::new(healthy))
    }
    /// The seen list loaded from disk without error (or there was none yet), or was written since.
    pub fn healthy(&self)->bool{self.2.load(std::sync::atomic::Ordering::Relaxed)}
    fn first(&self,id:&str,expires:i64,now:i64)->bool{
        let Ok(mut m)=self.0.lock()else{return false};
        m.retain(|_,e|*e>now);
        if m.contains_key(id){return false;}
        m.insert(id.to_string(),expires);
        // Recorded before the command runs; if it cannot be recorded it does not run.
        if let Some(path)=&self.1{
            let tmp=path.with_extension("json.tmp");
            let ok=serde_json::to_vec(&*m).ok().is_some_and(|b|std::fs::write(&tmp,b).is_ok()&&std::fs::rename(&tmp,path).is_ok());
            if !ok{m.remove(id);return false;}
            self.2.store(true,std::sync::atomic::Ordering::Relaxed);
        }
        true
    }
}

/// The PC's checks, in the order of docs/51 §4. Any failure: the command is ignored.
pub fn open(env:&Envelope,device:&str,keys:&Keys,trust:&State,agent_start:i64,now:i64,seen:&Seen)->Result<Opened,Rejected>{
    let (d,c)=(uuid16(&env.device_id).ok_or(Rejected::Shape)?,uuid16(&env.command_id).ok_or(Rejected::Shape)?);
    if env.device_id!=device||!TYPES.contains(&env.kind.as_str()){return Err(Rejected::Shape);}
    // 1. A trusted phone signed exactly this envelope.
    let viewer=hex32(&env.viewer).ok_or(Rejected::Shape)?;
    let phone=trust.phones.iter().find(|p|p.ed25519==env.viewer.to_ascii_lowercase()).ok_or(Rejected::UnknownPhone)?;
    let ct=unb64(&env.ct).filter(|c|c.len()<=16*1024).ok_or(Rejected::Shape)?;
    let sig=unb64(&env.sig).ok_or(Rejected::Shape)?;
    verify(&viewer,&sig_message(&d,&c,&env.kind,env.created_at,env.expires,&viewer,&ct),&sig).map_err(|_|Rejected::Signature)?;
    // 2. Fresh, short-lived, created during this agent run.
    if env.expires<=now||env.expires-env.created_at>MAX_LIFETIME_MS||env.expires<env.created_at
        ||env.created_at>now+SKEW_MS||env.created_at<agent_start-START_GRACE_MS{return Err(Rejected::Expired);}
    if env.kind=="desk.open"&&env.expires-env.created_at>crate::desk::OPEN_MAX_LIFETIME_MS{return Err(Rejected::Expired);}
    // Remote desktop only with a replay list that loaded cleanly (round 9).
    if env.kind=="desk.open"&&!seen.healthy(){return Err(Rejected::ReplayStore);}
    // 3. Once.
    if !seen.first(&env.command_id,env.expires,now){return Err(Rejected::Replayed);}
    // 4. Decrypts, and the inner header repeats the outer one.
    let pt=keys.open(&seal_info(&d,&c,&viewer),b"",&ct).map_err(|_|Rejected::Decrypt)?;
    let mut inner:Value=serde_json::from_slice(&pt).map_err(|_|Rejected::Decrypt)?;
    let obj=inner.as_object_mut().ok_or(Rejected::Decrypt)?;
    let same=obj.remove("commandId")==Some(json!(env.command_id))&&obj.remove("type")==Some(json!(env.kind))
        &&obj.remove("createdAt")==Some(json!(env.created_at))&&obj.remove("expires")==Some(json!(env.expires));
    if !same{return Err(Rejected::Mismatch);}
    // 5. Only inner values from here on.
    let inner=match env.kind.as_str(){
        "decide"=>{
            #[derive(Deserialize)]#[serde(rename_all="camelCase",deny_unknown_fields)]
            struct D{approval_id:String,behavior:String,#[serde(default)]answers:Option<Value>,approval_digest:String,#[serde(default)]remember:Option<String>}
            let x:D=serde_json::from_value(inner).map_err(|_|Rejected::Mismatch)?;
            if !matches!(x.behavior.as_str(),"allow"|"deny")||hex(&x.approval_digest).is_none_or(|h|h.len()!=32){return Err(Rejected::Mismatch);}
            if x.remember.as_deref().is_some_and(|r|!matches!(r,"session"|"project"))||x.remember.is_some()&&x.behavior!="allow"{return Err(Rejected::Mismatch);}
            Inner::Decide{approval_id:x.approval_id,behavior:x.behavior,answers:x.answers,approval_digest:x.approval_digest,remember:x.remember}
        }
        "desk.open"=>{
            #[derive(Deserialize)]#[serde(rename_all="camelCase",deny_unknown_fields)]
            struct O{session_id:String,perm:String,offer:String,#[serde(default)]#[allow(dead_code)]client:Option<Value>}
            let x:O=serde_json::from_value(inner).map_err(|_|Rejected::Mismatch)?;
            let perm=crate::desk::Level::parse(&x.perm).ok_or(Rejected::Mismatch)?;
            if uuid16(&x.session_id).is_none()||x.session_id==env.command_id||x.offer.len()>crate::desk::MAX_SDP{return Err(Rejected::Mismatch);}
            Inner::DeskOpen{command_id:env.command_id.clone(),session_id:x.session_id,perm,offer:x.offer,viewer}
        }
        "desk.close"=>{
            #[derive(Deserialize)]#[serde(rename_all="camelCase",deny_unknown_fields)]struct C{session_id:String}
            let x:C=serde_json::from_value(inner).map_err(|_|Rejected::Mismatch)?;
            if uuid16(&x.session_id).is_none(){return Err(Rejected::Mismatch);}
            Inner::DeskClose{session_id:x.session_id,viewer}
        }
        "away"=>{
            #[derive(Deserialize)]#[serde(deny_unknown_fields)]struct A{on:bool}
            Inner::Away{on:serde_json::from_value::<A>(inner).map_err(|_|Rejected::Mismatch)?.on}
        }
        _=>{
            let mut v=inner;
            let o=v.as_object_mut().ok_or(Rejected::Mismatch)?;
            o.insert("commandId".into(),json!(env.command_id));o.insert("type".into(),json!(env.kind));o.insert("expiresAt".into(),json!(env.expires));
            Inner::Command(serde_json::from_value(v).map_err(|_|Rejected::Mismatch)?)
        }
    };
    Ok(Opened{inner,phone_id:phone.id.clone()})
}

/// See [`Runtime::trusted_viewers`].
pub fn viewers_on(state:&State,origin:&str)->Option<Vec<String>>{
    if state.phones.is_empty(){return None;}
    state.phones.iter().map(|p|p.login_on(origin).map(str::to_string)).collect()
}

/// The agent's end-to-end state: this PC's keys, the trusted phones (re-read when the desktop
/// app changes them) and the command ids already acted on.
pub struct Runtime{keys:Keys,mac:Vec<u8>,dir:std::path::PathBuf,device:String,started:i64,seen:Seen,
    cache:Mutex<(Option<std::time::SystemTime>,crate::trust::Loaded)>}
impl Runtime{
    /// None where the OS vault is not available (end-to-end features stay off).
    pub fn open(dir:&std::path::Path,device:&str,now:i64)->Option<Self>{
        let (keys,mac)=crate::trust::vault_secrets().ok()?;
        Some(Runtime{keys,mac,dir:dir.to_path_buf(),device:device.to_string(),started:now,seen:Seen::persistent(dir,now),cache:Mutex::new((None,crate::trust::Loaded::Missing))})
    }
    fn trust(&self)->crate::trust::Loaded{
        let mtime=std::fs::metadata(crate::trust::path(&self.dir)).and_then(|m|m.modified()).ok();
        let Ok(mut c)=self.cache.lock()else{return crate::trust::Loaded::Tampered};
        if c.0!=mtime||mtime.is_none(){*c=(mtime,crate::trust::load(&self.dir,&self.mac));}
        match &c.1{crate::trust::Loaded::Missing=>crate::trust::Loaded::Missing,crate::trust::Loaded::Ok(s)=>crate::trust::Loaded::Ok(s.clone()),crate::trust::Loaded::Tampered=>crate::trust::Loaded::Tampered}
    }
    /// Signed commands required: after the first pairing, and whenever the trust file was
    /// edited outside Pygg Sync (then nothing is accepted until the desktop app starts over).
    pub fn required(&self)->bool{
        match self.trust(){crate::trust::Loaded::Missing=>false,crate::trust::Loaded::Ok(s)=>s.required,crate::trust::Loaded::Tampered=>true}
    }
    /// Short ids of the phones this PC trusts (first 8 bytes of SHA-256 of each Ed25519 key, hex),
    /// so a phone can see that it was removed and offer to pair again. Public-key hashes only.
    pub fn trusted_ids(&self)->Vec<String>{
        match self.trust(){crate::trust::Loaded::Ok(s)=>s.phones.iter().filter_map(|p|hex32(&p.ed25519)).map(|k|to_hex(&sha256(&k)[..8])).collect(),_=>vec![]}
    }
    pub fn device(&self)->&str{&self.device}
    pub fn keys(&self)->&Keys{&self.keys}
    /// The stored epoch (None when there is no valid trust state).
    pub fn epoch(&self)->Option<u64>{match self.trust(){crate::trust::Loaded::Ok(s)=>Some(s.epoch),_=>None}}
    /// Start a new epoch in the trust state and return it.
    pub fn new_epoch(&self)->Option<u64>{
        crate::trust::locked(&self.dir,||{
            let crate::trust::Loaded::Ok(mut s)=crate::trust::load(&self.dir,&self.mac)else{anyhow::bail!("no trust state")};
            s.epoch=s.epoch.checked_add(1).ok_or_else(||anyhow::anyhow!("epoch"))?;
            crate::trust::save(&self.dir,&self.mac,&s)?;Ok(s.epoch)
        }).ok()
    }
    /// Relay logins of the trusted phones on the relay at `origin`, when every one of them has one
    /// there. Otherwise None (no filter): a phone without a login on this relay (paired on another
    /// relay or account, or before logins were recorded) must still see the PC to pair again.
    pub fn trusted_viewers(&self,origin:&str)->Option<Vec<String>>{
        match self.trust(){crate::trust::Loaded::Ok(s)=>viewers_on(&s,origin),_=>None}
    }
    /// (short id, X25519 key) of each trusted phone: who gets the heartbeat's content key.
    pub fn wrap_targets(&self)->Vec<(String,[u8;32])>{
        match self.trust(){crate::trust::Loaded::Ok(s)=>s.phones.iter().filter_map(|p|Some((to_hex(&sha256(&hex32(&p.ed25519)?)[..8]),hex32(&p.x25519)?))).collect(),_=>vec![]}
    }
    /// (X25519, Ed25519) of a trusted phone by its trust-state id.
    pub fn phone(&self,id:&str)->Option<([u8;32],[u8;32])>{
        match self.trust(){crate::trust::Loaded::Ok(s)=>s.phones.iter().find(|p|p.id==id).and_then(|p|Some((hex32(&p.x25519)?,hex32(&p.ed25519)?))),_=>None}
    }
    /// Remote desktop settings (`desk.json`); off when the file fails its checks.
    pub fn desk(&self)->crate::desk::Config{crate::desk::load(&self.dir,&self.mac).0}
    pub fn save_desk(&self,c:&crate::desk::Config)->anyhow::Result<()>{crate::desk::save(&self.dir,&self.mac,c)}
    /// Remote Desktop switch, as the heartbeat reports it: only with signed commands required.
    pub fn desk_enabled(&self)->bool{self.required()&&self.desk().enabled}
    /// May this phone (Ed25519 key) hold a session at `want` right now?
    pub fn desk_allows(&self,phone:&[u8;32],want:crate::desk::Level)->Result<(),&'static str>{
        let crate::trust::Loaded::Ok(state)=self.trust()else{return Err("not_allowed")};
        if !state.required{return Err("not_allowed");}
        crate::desk::decide(&self.desk(),&state,&to_hex(phone),want)
    }
    pub fn open_command(&self,raw:&Value,now:i64)->Result<Opened,Rejected>{
        let env:Envelope=serde_json::from_value(raw.clone()).map_err(|_|Rejected::Shape)?;
        let crate::trust::Loaded::Ok(state)=self.trust()else{return Err(Rejected::UnknownPhone)};
        open(&env,&self.device,&self.keys,&state,self.started,now,&self.seen)
    }
}
