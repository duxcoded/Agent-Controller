//! docs/51 step 4: what the PC sends is signed by the PC and readable only by its trusted phones.
//!
//! **Heartbeat.** Once signed commands are required, the relay gets a plaintext *skeleton* (what it
//! needs for routing, push and expiry) and an `e2ee` envelope:
//! - `epoch`, `seq`: a new epoch at agent start, when a phone is added or removed, every 24 h and
//!   before 2^20 heartbeats; `seq` counts up within it. Phones keep a high-water mark per PC.
//! - `keys`: per trusted phone `{id, ct}`, an HPKE seal of the epoch's 16-byte content key to the
//!   phone's X25519 key, info = frame("pygg-sync wrap v1", device, epoch, id).
//! - `box`: AES-128-GCM under the content key of the *whole* heartbeat as the PC built it (padded
//!   to 4 KB buckets), AAD = frame("pygg-sync hb v1", device, epoch, seq).
//! - `sig`: the PC's Ed25519 signature over frame("pygg-sync hb-sig v1", device, epoch, seq,
//!   SHA-256(keys frame), SHA-256(box)).
//!
//! The phone shows only what is in a verified box. The skeleton is for the relay; the relay may
//! age or drop parts of it, so it is not signed (the phone takes from the relay only liveness and
//! which approvals are still open, which a relay can withhold anyway).
//!
//! **Replies** (chat, diff) are sealed to the phone that asked: HPKE to its X25519 key with info =
//! frame("pygg-sync reply v1", device, commandId, phone Ed25519), signed by the PC over
//! frame("pygg-sync reply-sig v1", device, commandId, phone Ed25519, SHA-256(sealed)).
use pygg_sync_e2ee::{frame,hpke,pad,sha256,unpad,verify,Keys};
use serde_json::{Value,json};
use zeroize::Zeroizing;

pub const BOX_BUCKET:usize=4096;
pub const MAX_SEQ:u64=1<<20;
pub const EPOCH_MAX_AGE:std::time::Duration=std::time::Duration::from_secs(24*3600);

fn b64(d:&[u8])->String{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(d)}
fn unb64(s:&str)->Option<Vec<u8>>{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(s).ok()}
fn uuid16(s:&str)->Option<[u8;16]>{uuid::Uuid::parse_str(s).ok().filter(|u|u.hyphenated().to_string()==s).map(|u|*u.as_bytes())}
fn id8(s:&str)->Option<Vec<u8>>{crate::trust::hex(s).filter(|b|b.len()==8)}

fn wrap_info(device:&[u8;16],epoch:u64,id:&[u8])->Vec<u8>{frame("pygg-sync wrap v1",&[device,&epoch.to_be_bytes(),id])}
fn box_aad(device:&[u8;16],epoch:u64,seq:u64)->Vec<u8>{frame("pygg-sync hb v1",&[device,&epoch.to_be_bytes(),&seq.to_be_bytes()])}
fn keys_frame(keys:&[(Vec<u8>,Vec<u8>)])->Vec<u8>{
    let fields:Vec<&[u8]>=keys.iter().flat_map(|(id,ct)|[id.as_slice(),ct.as_slice()]).collect();
    frame("pygg-sync hb-keys v1",&fields)
}
fn hb_sig_message(device:&[u8;16],epoch:u64,seq:u64,keys:&[u8],boxed:&[u8])->Vec<u8>{
    frame("pygg-sync hb-sig v1",&[device,&epoch.to_be_bytes(),&seq.to_be_bytes(),&sha256(keys),&sha256(boxed)])
}

/// The plaintext the relay keeps: ids, states and times, no names, prompts, replies, summaries,
/// usage, folder names or project data, nor the PC's name (the relay sees "PC").
pub fn skeleton(full:&Value)->Value{
    let mut s=serde_json::Map::new();
    for k in ["protocol","deviceId","platform","providers","inventory","collectorEnabled","away","remoteControl","remoteDesktop","commandResults","signed","trustedPhones","viewers"]{
        if let Some(v)=full.get(k){s.insert(k.into(),v.clone());}
    }
    // Step 5: the PC's own name is in the box only.
    s.insert("name".into(),json!("PC"));
    if let Some(rows)=full.get("sessions").and_then(Value::as_array){
        s.insert("sessions".into(),Value::Array(rows.iter().map(|r|{let mut r=r.clone();if let Some(o)=r.as_object_mut(){for k in ["project","activity","lastReply"]{o.remove(k);}}r}).collect()));
    }
    if let Some(rows)=full.get("approvals").and_then(Value::as_array).filter(|a|!a.is_empty()){
        s.insert("approvals".into(),Value::Array(rows.iter().map(|a|{
            let mut o=json!({"approvalId":a["approvalId"],"sessionKey":a["sessionKey"],"tool":"Private","summary":"","createdAt":a["createdAt"],"expiresAt":a["expiresAt"]});
            if let Some(p)=a.get("provider"){o["provider"]=p.clone();}o
        }).collect()));
    }
    if let Some(rows)=full.get("managed").and_then(Value::as_array).filter(|a|!a.is_empty()){
        s.insert("managed".into(),Value::Array(rows.iter().map(|m|{let mut m=m.clone();m["activity"]=Value::Null;m["lastMessage"]=json!("");m}).collect()));
    }
    if let Some(rows)=full.get("queues").and_then(Value::as_array).filter(|a|!a.is_empty()){
        s.insert("queues".into(),Value::Array(rows.iter().map(|q|{
            let mut q=q.clone();
            if let Some(tasks)=q.get_mut("tasks").and_then(Value::as_array_mut){for t in tasks{t["preview"]=json!("");}}q
        }).collect()));
    }
    Value::Object(s)
}

/// One sealed heartbeat (pure; see Sealer for epochs and the content key).
pub fn seal_heartbeat(device:&str,epoch:u64,seq:u64,key:&[u8;16],phones:&[(String,[u8;32])],signer:&Keys,full:&Value)->Option<Value>{
    let d=uuid16(device)?;
    let keys:Vec<(Vec<u8>,Vec<u8>)>=phones.iter().filter_map(|(id,x)|{let i=id8(id)?;Some((i.clone(),hpke::seal(x,&wrap_info(&d,epoch,&i),b"",key).ok()?))}).collect();
    let boxed=pygg_sync_e2ee::seal_box(key,epoch,seq,&box_aad(&d,epoch,seq),&pad(&serde_json::to_vec(full).ok()?,BOX_BUCKET));
    let sig=signer.sign(&hb_sig_message(&d,epoch,seq,&keys_frame(&keys),&boxed));
    let mut out=skeleton(full);
    out["e2ee"]=json!({"epoch":epoch,"seq":seq,"keys":keys.iter().map(|(i,c)|json!({"id":crate::trust::to_hex(i),"ct":b64(c)})).collect::<Vec<_>>(),"box":b64(&boxed),"sig":b64(&sig)});
    Some(out)
}

#[derive(Debug,PartialEq,Eq)]
pub enum Unverified{Shape,Signature,NotForThisPhone,Replay,Decrypt}
/// The phone's side (reference for the app and the tests): verify with the pinned PC key, check
/// (epoch, seq) against the high-water mark, unwrap this phone's key, open the box.
pub fn open_heartbeat(device:&str,pc_ed25519:&[u8;32],phone:&Keys,high_water:(u64,u64),hb:&Value)->Result<(u64,u64,Value),Unverified>{
    use Unverified::*;
    let env=hb.get("e2ee").ok_or(Shape)?;
    let d=uuid16(device).ok_or(Shape)?;
    let (epoch,seq)=(env["epoch"].as_u64().ok_or(Shape)?,env["seq"].as_u64().ok_or(Shape)?);
    let keys:Vec<(Vec<u8>,Vec<u8>)>=env["keys"].as_array().ok_or(Shape)?.iter()
        .map(|k|Some((id8(k["id"].as_str()?)?,unb64(k["ct"].as_str()?)?))).collect::<Option<_>>().ok_or(Shape)?;
    let boxed=unb64(env["box"].as_str().ok_or(Shape)?).ok_or(Shape)?;
    let sig=unb64(env["sig"].as_str().ok_or(Shape)?).ok_or(Shape)?;
    verify(pc_ed25519,&hb_sig_message(&d,epoch,seq,&keys_frame(&keys),&boxed),&sig).map_err(|_|Signature)?;
    if (epoch,seq)<high_water{return Err(Replay);}
    let me=sha256(&phone.public().ed25519)[..8].to_vec();
    let (_,ct)=keys.iter().find(|(i,_)|*i==me).ok_or(NotForThisPhone)?;
    let key:[u8;16]=phone.open(&wrap_info(&d,epoch,&me),b"",ct).map_err(|_|Decrypt)?.try_into().map_err(|_|Decrypt)?;
    let padded=pygg_sync_e2ee::open_box(&key,epoch,seq,&box_aad(&d,epoch,seq),&boxed).map_err(|_|Decrypt)?;
    let full=serde_json::from_slice(unpad(&padded).map_err(|_|Decrypt)?).map_err(|_|Decrypt)?;
    Ok((epoch,seq,full))
}

/// The agent's heartbeat epochs: the content key lives only in memory; the epoch counter is
/// persisted with the trust state (MACed), so a counter never repeats.
pub struct Sealer{epoch:u64,key:Zeroizing<[u8;16]>,seq:u64,since:std::time::Instant}
impl Default for Sealer{fn default()->Self{Sealer{epoch:0,key:Zeroizing::new([0;16]),seq:0,since:std::time::Instant::now()}}}
impl Sealer{
    /// The heartbeat to send while signatures are required: skeleton + envelope, or the skeleton
    /// alone if the envelope cannot be made (phones then show "Can't verify this PC"). Never the
    /// plaintext heartbeat.
    pub fn seal(&mut self,rt:&crate::signed::Runtime,full:&Value)->Value{
        self.try_seal(rt,full).unwrap_or_else(||skeleton(full))
    }
    fn try_seal(&mut self,rt:&crate::signed::Runtime,full:&Value)->Option<Value>{
        let stored=rt.epoch()?;
        // A new epoch at agent start, after 24 h and before the seq cap; a phone added or
        // removed in the desktop app bumps the stored epoch, and the agent re-keys at once.
        if self.epoch==0||self.seq>=MAX_SEQ||self.since.elapsed()>=EPOCH_MAX_AGE{self.rekey(rt.new_epoch()?);}
        else if stored>self.epoch{self.rekey(stored);}
        self.seq+=1;
        // The phone checks this against its own clock: a relay replaying an old box cannot make
        // the PC look live (docs/51 section 10).
        let mut full=full.clone();full["sentAt"]=json!(crate::contract::now_ms());
        seal_heartbeat(rt.device(),self.epoch,self.seq,&self.key,&rt.wrap_targets(),rt.keys(),&full)
    }
    fn rekey(&mut self,epoch:u64){self.epoch=epoch;self.key=pygg_sync_e2ee::content_key();self.seq=0;self.since=std::time::Instant::now();}
}

/// A reply (chat or diff) for the phone that asked.
pub fn seal_reply(device:&str,command_id:&str,phone_x25519:&[u8;32],phone_ed25519:&[u8;32],signer:&Keys,body:&Value)->Option<Value>{
    let (d,c)=(uuid16(device)?,uuid16(command_id)?);
    let info=frame("pygg-sync reply v1",&[&d,&c,phone_ed25519]);
    let sealed=hpke::seal(phone_x25519,&info,b"",&pad(&serde_json::to_vec(body).ok()?,BOX_BUCKET)).ok()?;
    let sig=signer.sign(&frame("pygg-sync reply-sig v1",&[&d,&c,phone_ed25519,&sha256(&sealed)]));
    Some(json!({"commandId":command_id,"sealed":b64(&sealed),"sig":b64(&sig)}))
}
/// The phone's side of seal_reply.
pub fn open_reply(device:&str,pc_ed25519:&[u8;32],phone:&Keys,v:&Value)->Result<Value,Unverified>{
    use Unverified::*;
    let command_id=v["commandId"].as_str().ok_or(Shape)?;
    let (d,c)=(uuid16(device).ok_or(Shape)?,uuid16(command_id).ok_or(Shape)?);
    let sealed=unb64(v["sealed"].as_str().ok_or(Shape)?).ok_or(Shape)?;
    let sig=unb64(v["sig"].as_str().ok_or(Shape)?).ok_or(Shape)?;
    let me=phone.public().ed25519;
    verify(pc_ed25519,&frame("pygg-sync reply-sig v1",&[&d,&c,&me,&sha256(&sealed)]),&sig).map_err(|_|Signature)?;
    let padded=phone.open(&frame("pygg-sync reply v1",&[&d,&c,&me]),b"",&sealed).map_err(|_|Decrypt)?;
    serde_json::from_slice(unpad(&padded).map_err(|_|Decrypt)?).map_err(|_|Decrypt)
}
