//! Face-to-face pairing of a phone with this PC (docs/51 §3).
//!
//! 1. The desktop app shows [`Offer::qr`]: PC public keys, a one-time secret and a nonce. The
//!    secret never goes to the relay.
//! 2. The phone sends a [`request`] through the relay's pairing mailbox: its name and keys sealed
//!    to this PC, a MAC with the QR secret over the whole transcript, and its own signature
//!    (proof it holds the key).
//! 3. [`Pairing::receive`] checks all of it and queues a [`Candidate`]; nothing is trusted until
//!    the user clicks Add in the desktop app ([`Pairing::confirm`]). An offer works once.
use pygg_sync_e2ee::{frame,hpke,unframe,Keys,PublicKeys};
use std::collections::HashMap;
use std::sync::Mutex;

pub const QR_PREFIX:&str="pygg-sync:pair:1:";
/// QR v2 (one-QR onboarding): the v1 fields plus a one-time relay code and the relay origin, so a
/// phone that is not connected yet connects and pairs from one scan. The pairing protocol itself
/// (transcript, MAC, signature) is the same as v1.
pub const QR2_PREFIX:&str="pygg-sync:pair:2:";
pub const OFFER_TTL_MS:i64=5*60_000;
const MAX_OFFERS:usize=4;
const MAX_CANDIDATES:usize=4;
const MAX_NAME:usize=64;
const VERSION:u8=1;

#[derive(Debug,PartialEq,Eq)]
pub enum Rejected{Malformed,UnknownOffer,Expired,Used,Mac,Signature,Full}
impl Rejected{
    /// What the desktop app tells the user.
    pub fn explain(&self)->&'static str{match self{
        Rejected::Malformed=>"A pairing request could not be read. Update the Pygg Sync app on the phone.",
        Rejected::UnknownOffer=>"A phone answered a QR this PC no longer shows. Show a new QR and scan again.",
        Rejected::Expired=>"The QR expired before the phone answered. Show a new QR.",
        Rejected::Used=>"That QR was already used. Show a new QR for each phone.",
        Rejected::Mac|Rejected::Signature=>"A pairing request did not match the QR on this screen and was refused. If you did not just scan it, someone may be trying to pair.",
        Rejected::Full=>"Too many phones are waiting. Add or decline them first.",
    }}
}

struct Offer{secret:[u8;32],expires:i64,used:bool,order:u64}
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct Candidate{pub id:String,pub name:String,pub keys:PublicKeys,pub fingerprint:String,pub expires:i64,
    /// The relay login that delivered the request, and that relay's origin (filled in by [`Desktop::poll`]).
    pub viewer_id:Option<String>,pub viewer_origin:Option<String>}

pub struct Pairing{device:[u8;16],pc:PublicKeys,offers:Mutex<HashMap<[u8;16],Offer>>,candidates:Mutex<Vec<Candidate>>,made:std::sync::atomic::AtomicU64}

fn uuid_bytes(device:&str)->Option<[u8;16]>{uuid::Uuid::parse_str(device).ok().map(|u|*u.as_bytes())}
fn b64(data:&[u8])->String{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(data)}
pub fn unb64(text:&str)->Option<Vec<u8>>{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(text).ok()}

/// The transcript both MAC and phone signature cover.
fn transcript(device:&[u8;16],pc:&PublicKeys,nonce:&[u8;16],expires:i64,phone:&PublicKeys,name:&[u8])->Vec<u8>{
    frame("pygg-sync pair v1",&[&[VERSION],device,&pc.x25519,&pc.ed25519,nonce,&expires.to_be_bytes(),&phone.x25519,&phone.ed25519,name])
}
fn seal_info(device:&[u8;16],nonce:&[u8;16])->Vec<u8>{frame("pygg-sync pair-seal v1",&[device,nonce])}

/// The QR content for an offer (fixed binary layout, base64url).
/// One-time relay code and origin carried by a v2 QR.
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct RelayCode{pub origin:String,pub code:[u8;32]}
fn valid_origin(o:&str)->bool{
    o.len()<=200&&o.starts_with("https://")&&!o.ends_with('/')&&o[8..].chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,'.'|'-'|':'))&&o.len()>8
}
fn qr(device:&[u8;16],pc:&PublicKeys,secret:&[u8;32],nonce:&[u8;16],expires:i64,relay:Option<&RelayCode>)->String{
    let mut b=vec![if relay.is_some(){2}else{VERSION}];
    for part in [device.as_slice(),&pc.x25519,&pc.ed25519,secret,nonce,&expires.to_be_bytes()]{b.extend_from_slice(part);}
    match relay{
        Some(r)=>{b.extend_from_slice(&r.code);b.extend_from_slice(r.origin.as_bytes());format!("{QR2_PREFIX}{}",b64(&b))}
        None=>format!("{QR_PREFIX}{}",b64(&b)),
    }
}
/// Fields of a QR, as the phone reads them.
pub struct ScannedOffer{pub device:[u8;16],pub pc:PublicKeys,pub secret:[u8;32],pub nonce:[u8;16],pub expires:i64,pub relay:Option<RelayCode>}
pub fn scan(text:&str)->Option<ScannedOffer>{
    let (b,v2)=if let Some(rest)=text.strip_prefix(QR2_PREFIX){(unb64(rest)?,true)}else{(unb64(text.strip_prefix(QR_PREFIX)?)?,false)};
    const BASE:usize=1+16+32+32+32+16+8;
    if b.len()<BASE||b[0]!=if v2{2}else{VERSION}||(!v2&&b.len()!=BASE){return None;}
    let take=|from:usize,len:usize|b[from..from+len].to_vec();
    let relay=if v2{
        if b.len()<BASE+32+9{return None;}
        let origin=String::from_utf8(b[BASE+32..].to_vec()).ok().filter(|o|valid_origin(o))?;
        Some(RelayCode{origin,code:take(BASE,32).try_into().ok()?})
    }else{None};
    Some(ScannedOffer{device:take(1,16).try_into().ok()?,pc:PublicKeys{x25519:take(17,32).try_into().ok()?,ed25519:take(49,32).try_into().ok()?},
        secret:take(81,32).try_into().ok()?,nonce:take(113,16).try_into().ok()?,expires:i64::from_be_bytes(take(129,8).try_into().ok()?),relay})
}

/// What a phone sends (the Dart app mirrors this; tests use it as the phone).
pub fn request(offer:&ScannedOffer,phone:&Keys,name:&str)->Option<Vec<u8>>{
    let p=phone.public();
    let inner=frame("pygg-sync pair-inner v1",&[name.as_bytes(),&p.x25519,&p.ed25519]);
    let sealed=hpke::seal(&offer.pc.x25519,&seal_info(&offer.device,&offer.nonce),b"",&inner).ok()?;
    let t=transcript(&offer.device,&offer.pc,&offer.nonce,offer.expires,&p,name.as_bytes());
    let mac=pygg_sync_e2ee::pair_mac(&offer.secret,&t);
    let sig=phone.sign(&frame("pygg-sync pair-sig v1",&[&t]));
    Some(frame("pygg-sync pair-req v1",&[&offer.nonce,&sealed,&mac,&sig]))
}

impl Pairing{
    pub fn new(device:&str,pc:PublicKeys)->Option<Self>{
        Some(Pairing{device:uuid_bytes(device)?,pc,offers:Mutex::new(HashMap::new()),candidates:Mutex::new(vec![]),made:std::sync::atomic::AtomicU64::new(0)})
    }
    /// A new QR (at most 4 live offers; the oldest goes).
    pub fn offer(&self,now:i64)->String{self.offer_relay(now,None)}
    /// A new QR that also carries a one-time relay code (v2), when the PC could get one.
    pub fn offer_relay(&self,now:i64,relay:Option<&RelayCode>)->String{
        let (secret,nonce)=(pygg_sync_e2ee::random::<32>(),pygg_sync_e2ee::random::<16>());
        let expires=now+OFFER_TTL_MS;
        let mut offers=self.offers.lock().expect("offers");
        offers.retain(|_,o|o.expires>now&&!o.used);
        while offers.len()>=MAX_OFFERS{let oldest=*offers.iter().min_by_key(|(_,o)|o.order).map(|(k,_)|k).expect("non-empty");offers.remove(&oldest);}
        let order=self.made.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
        offers.insert(nonce,Offer{secret,expires,used:false,order});
        qr(&self.device,&self.pc,&secret,&nonce,expires,relay)
    }
    /// An offer with given values (cross-language vectors and tests only).
    #[doc(hidden)]
    pub fn offer_with(&self,secret:[u8;32],nonce:[u8;16],expires:i64)->String{
        let order=self.made.fetch_add(1,std::sync::atomic::Ordering::Relaxed);
        self.offers.lock().expect("offers").insert(nonce,Offer{secret,expires,used:false,order});
        qr(&self.device,&self.pc,&secret,&nonce,expires,None)
    }
    /// Checks a request from the relay mailbox. On success the offer is used up and the phone
    /// waits for the user's click.
    pub fn receive(&self,keys:&Keys,data:&[u8],now:i64)->Result<Candidate,Rejected>{
        let f=unframe("pygg-sync pair-req v1",data,4).map_err(|_|Rejected::Malformed)?;
        let nonce:[u8;16]=f[0].as_slice().try_into().map_err(|_|Rejected::Malformed)?;
        let (secret,expires)={
            let offers=self.offers.lock().expect("offers");
            let o=offers.get(&nonce).ok_or(Rejected::UnknownOffer)?;
            if o.used{return Err(Rejected::Used);}
            if o.expires<=now{return Err(Rejected::Expired);}
            (o.secret,o.expires)
        };
        let inner=keys.open(&seal_info(&self.device,&nonce),b"",&f[1]).map_err(|_|Rejected::Malformed)?;
        let i=unframe("pygg-sync pair-inner v1",&inner,3).map_err(|_|Rejected::Malformed)?;
        let name=String::from_utf8(i[0].clone()).ok().filter(|n|!n.trim().is_empty()&&n.chars().count()<=MAX_NAME&&!n.chars().any(char::is_control)).ok_or(Rejected::Malformed)?;
        let phone=PublicKeys{x25519:i[1].as_slice().try_into().map_err(|_|Rejected::Malformed)?,ed25519:i[2].as_slice().try_into().map_err(|_|Rejected::Malformed)?};
        let t=transcript(&self.device,&self.pc,&nonce,expires,&phone,name.as_bytes());
        if !pygg_sync_e2ee::pair_mac_ok(&secret,&t,&f[2]){return Err(Rejected::Mac);}
        pygg_sync_e2ee::verify(&phone.ed25519,&frame("pygg-sync pair-sig v1",&[&t]),&f[3]).map_err(|_|Rejected::Signature)?;
        let mut candidates=self.candidates.lock().expect("candidates");
        candidates.retain(|c|c.expires>now);
        if candidates.len()>=MAX_CANDIDATES{return Err(Rejected::Full);}
        if let Some(o)=self.offers.lock().expect("offers").get_mut(&nonce){o.used=true;}
        let c=Candidate{id:uuid::Uuid::new_v4().to_string(),name,fingerprint:pygg_sync_e2ee::fingerprint(&phone),keys:phone,expires:now+OFFER_TTL_MS,viewer_id:None,viewer_origin:None};
        candidates.push(c.clone());Ok(c)
    }
    /// Records the relay login (and its relay) that delivered a candidate's request.
    pub fn set_viewer(&self,id:&str,viewer:&str,origin:&str){
        let Some(origin)=crate::trust::origin(origin)else{return};
        if let Ok(mut c)=self.candidates.lock(){if let Some(c)=c.iter_mut().find(|c|c.id==id){c.viewer_id=Some(viewer.to_string());c.viewer_origin=Some(origin);}}
    }
    pub fn candidates(&self,now:i64)->Vec<Candidate>{
        let mut c=self.candidates.lock().expect("candidates");c.retain(|c|c.expires>now);c.clone()
    }
    /// The user clicked Add (or Decline): removes the candidate and returns it when accepted.
    pub fn confirm(&self,id:&str,accept:bool,now:i64)->Option<Candidate>{
        let mut c=self.candidates.lock().expect("candidates");c.retain(|c|c.expires>now);
        let pos=c.iter().position(|c|c.id==id)?;let cand=c.remove(pos);accept.then_some(cand)
    }
}

/// Adds a confirmed phone to the trust state: sets "required" and starts a new epoch. A phone
/// already trusted (same Ed25519 key) that pairs again, e.g. after signing in to the relay anew,
/// keeps its entry: it takes the new name, keys and relay login (when the request came with one).
pub fn trust(state:&mut crate::trust::State,c:&Candidate,now:i64)->Result<crate::trust::Phone,&'static str>{
    let viewer=c.viewer_id.clone().zip(c.viewer_origin.clone());
    if let Some(p)=state.phones.iter_mut().find(|p|p.ed25519==crate::trust::to_hex(&c.keys.ed25519)){
        p.name=c.name.clone();p.x25519=crate::trust::to_hex(&c.keys.x25519);
        if let Some((v,o))=viewer{p.viewer_id=Some(v);p.viewer_origin=Some(o);}
        let phone=p.clone();state.required=true;state.epoch+=1;return Ok(phone);
    }
    if state.phones.len()>=crate::trust::MAX_PHONES{return Err("too many phones");}
    let (viewer_id,viewer_origin)=viewer.unzip();
    let phone=crate::trust::Phone{id:uuid::Uuid::new_v4().to_string(),name:c.name.clone(),x25519:crate::trust::to_hex(&c.keys.x25519),ed25519:crate::trust::to_hex(&c.keys.ed25519),added_at:now,viewer_id,viewer_origin};
    state.phones.push(phone.clone());state.required=true;state.epoch+=1;Ok(phone)
}
/// Removes a phone; a new epoch so its content key stops working. "required" stays set.
pub fn forget(state:&mut crate::trust::State,phone_id:&str)->bool{
    let before=state.phones.len();state.phones.retain(|p|p.id!=phone_id);
    let removed=state.phones.len()!=before;if removed{state.epoch+=1;}removed
}
/// The relay login to sign out when removing `phone`, given the relay this PC is connected to
/// now: only a login on that same relay (another relay's login means nothing there).
pub fn sign_out_login(phone:&crate::trust::Phone,current_origin:&str)->Option<String>{phone.login_on(current_origin).map(str::to_string)}

/// The desktop app's side of pairing. Runs in the desktop process, not behind the local
/// collector API: that API's token is also used by hooks, so an agent session could otherwise
/// create a QR, answer it and accept its own key.
pub struct Desktop{pairing:Pairing,keys:Keys,mac_key:Vec<u8>,dir:std::path::PathBuf}
impl Desktop{
    pub fn open(dir:&std::path::Path)->anyhow::Result<Self>{
        let device=crate::local::device_id(dir)?;
        let (keys,mac_key)=crate::trust::vault_secrets()?;
        let pairing=Pairing::new(&device,keys.public()).ok_or_else(||anyhow::anyhow!("device id"))?;
        Ok(Desktop{pairing,keys,mac_key,dir:dir.to_path_buf()})
    }
    fn state(&self)->Result<crate::trust::State,&'static str>{
        match crate::trust::load(&self.dir,&self.mac_key){
            crate::trust::Loaded::Missing=>Ok(crate::trust::State::default()),
            crate::trust::Loaded::Ok(s)=>Ok(s),
            crate::trust::Loaded::Tampered=>Err("tampered"),
        }
    }
    pub fn status(&self,now:i64)->serde_json::Value{
        let state=self.state();
        serde_json::json!({
            "fingerprint":pygg_sync_e2ee::fingerprint(&self.keys.public()),
            "tampered":state.is_err(),
            "required":state.as_ref().map(|s|s.required).unwrap_or(true),
            "phones":state.map(|s|s.phones.iter().map(|p|serde_json::json!({"id":p.id,"name":p.name,"fingerprint":p.fingerprint(),"addedAt":p.added_at})).collect::<Vec<_>>()).unwrap_or_default(),
            "candidates":self.pairing.candidates(now).iter().map(|c|serde_json::json!({"id":c.id,"name":c.name,"fingerprint":c.fingerprint})).collect::<Vec<_>>(),
        })
    }
    /// The "Add a phone" QR. With a relay connection it also carries a one-time phone code, so a
    /// phone that is not connected yet connects and pairs from this one scan (QR v2). Also returns
    /// whether it does: without a code (no connection, relay unreachable or refusing) the QR is v1
    /// and the phone must already be connected to this PC's relay.
    pub async fn offer(&self,now:i64)->(String,bool){
        let relay=async{
            let c=pygg_sync_vault::connection().ok()??;
            let mut url=crate::relay::remote_endpoint(&c.origin).ok()?;url.set_path("/v1/devices/viewer-code");
            let r=crate::relay::client().ok()?.post(url).bearer_auth(&c.token).header("content-type","application/json").body("{}").send().await.ok()?;
            if !r.status().is_success(){return None;}
            let v:serde_json::Value=r.json().await.ok()?;
            let code:[u8;32]=crate::trust::hex(v["code"].as_str()?)?.try_into().ok()?;
            Some(RelayCode{origin:c.origin.trim_end_matches('/').to_string(),code})
        }.await;
        (self.pairing.offer_relay(now,relay.as_ref()),relay.is_some())
    }
    /// Takes the relay's pairing mailbox for this PC and checks each request.
    /// Returns how many phones now wait for the user's click, and why any request was refused.
    pub async fn poll(&self,now:i64)->anyhow::Result<(usize,Vec<&'static str>)>{
        let c=pygg_sync_vault::connection()?.ok_or_else(||anyhow::anyhow!("not connected to a relay"))?;
        let mut url=crate::relay::remote_endpoint(&c.origin)?;url.set_path("/v1/devices/pairings");
        let r=crate::relay::client()?.get(url).bearer_auth(&c.token).send().await?;
        anyhow::ensure!(r.status().is_success(),"relay refused ({})",r.status().as_u16());
        let v:serde_json::Value=r.json().await?;
        let mut refused=vec![];
        // Each entry: {viewerId, request} (older relays: just the request string).
        for r in v["requests"].as_array().into_iter().flatten().take(8){
            let (req,viewer)=match r{serde_json::Value::String(s)=>(Some(s.as_str()),None),o=>(o["request"].as_str(),o["viewerId"].as_str())};
            let Some(req)=req else{refused.push(Rejected::Malformed.explain());continue};
            match unb64(req).ok_or(Rejected::Malformed).and_then(|bytes|self.pairing.receive(&self.keys,&bytes,now)){
                Ok(cand)=>{if let Some(v)=viewer.filter(|v|v.starts_with("paired-")&&v.len()<=64){self.pairing.set_viewer(&cand.id,v,&c.origin);}}
                Err(e)=>refused.push(e.explain()),
            }
        }
        Ok((self.pairing.candidates(now).len(),refused))
    }
    /// The user's click. Accepting adds the phone, turns "required" on and starts a new epoch.
    pub fn confirm(&self,id:&str,accept:bool,now:i64)->anyhow::Result<()>{
        let Some(c)=self.pairing.confirm(id,accept,now)else{return Ok(())};
        crate::trust::locked(&self.dir,||{
            let mut state=self.state().map_err(|e|anyhow::anyhow!(e))?;
            trust(&mut state,&c,now).map_err(|e|anyhow::anyhow!(e))?;
            crate::trust::save(&self.dir,&self.mac_key,&state)
        })
    }
    /// Removes a phone and signs it out of the relay when this PC created its login on the relay
    /// it is connected to now. Returns whether the relay signed it out (false: no login of this
    /// PC's on that relay, or the relay was unreachable).
    pub async fn forget(&self,phone_id:&str)->anyhow::Result<bool>{
        let phone=crate::trust::locked(&self.dir,||{
            let mut state=self.state().map_err(|e|anyhow::anyhow!(e))?;
            let phone=state.phones.iter().find(|p|p.id==phone_id).cloned();
            if forget(&mut state,phone_id){crate::trust::save(&self.dir,&self.mac_key,&state)?;}
            Ok(phone)
        })?;
        let Some(phone)=phone else{return Ok(false)};
        let signed_out=async{
            let c=pygg_sync_vault::connection().ok()??;
            let viewer=sign_out_login(&phone,&c.origin)?;
            let mut url=crate::relay::remote_endpoint(&c.origin).ok()?;url.set_path(&format!("/v1/devices/viewers/{viewer}"));
            // 200 {"revoked":false,"usedByAnotherPc":true}: another PC still uses that login, so it stays.
            let r=crate::relay::client().ok()?.delete(url).bearer_auth(&c.token).send().await.ok()?;
            if !r.status().is_success(){return Some(false);}
            Some(r.json::<serde_json::Value>().await.ok().is_none_or(|v|v["revoked"]!=false))
        }.await.unwrap_or(false);
        Ok(signed_out)
    }
    /// After a tampered trust file: start over with no phones, still "required", a later epoch.
    pub fn reset(&self)->anyhow::Result<()>{
        let state=crate::trust::State{epoch:now_epoch_floor(),required:true,phones:vec![]};
        crate::trust::locked(&self.dir,||crate::trust::save(&self.dir,&self.mac_key,&state))
    }
}
/// A tampered file's epoch cannot be trusted, so restart above any value it may have had.
fn now_epoch_floor()->u64{std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d|d.as_secs()).unwrap_or(1)}
