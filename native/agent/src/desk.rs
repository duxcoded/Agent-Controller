//! Remote desktop, R1d-3b (docs/remote-desktop/10-r1d3b-design.md and the round 9 changes).
//!
//! - **Permissions** (`desk.json`): a switch (default off) and per-phone grants keyed by the
//!   phone's full Ed25519 key *and* the time it was added to Trusted phones, so removing a phone
//!   and pairing it again does not bring a grant back. MACed with the trust key and anchored in the
//!   vault like `rules.json`; a file that fails either check reads as "off".
//! - **SDP checks** for the phone's offer and the helper's answer: one video m-line, one SHA-256
//!   fingerprint, one ICE ufrag/pwd, the expected direction, H.264 only.
//! - **Binding**: the PC signs `frame("pygg-sync desk-bind v1", ...)` over both pinned identities,
//!   the session, the permission, its expiry and SHA-256 of both SDPs (which carry both DTLS
//!   fingerprints and ICE credentials). str0m on each side then refuses a DTLS certificate that
//!   does not match the fingerprint in the signed SDP.
//! - **Session**: one helper process (`pygg-sync-desk`) per session, driven over stdin/stdout;
//!   it never sees this PC's long-term keys. It is stopped at the deadline, on `desk.close`, when
//!   the switch or the grant goes away, and with the agent (job object).
use crate::trust::{hex32,to_hex};
use pygg_sync_e2ee::{frame,sha256};
use serde::{Deserialize,Serialize};
use serde_json::{json,Value};
use std::path::{Path,PathBuf};

pub const BIND_LABEL:&str="pygg-sync desk-bind v1";
pub const PROTO:u32=1;
/// A `desk.open` may live at most this long (tighter than other commands).
pub const OPEN_MAX_LIFETIME_MS:i64=30_000;
/// Session length in the internal trial: the TURN credential lifetime, so no mid-session renewal.
pub const SESSION_MS:i64=3_600_000;
pub const MAX_SDP:usize=12*1024;
/// Error codes the phone may see (all part of the relay's COMMAND_ERRORS list).
pub const ERRORS:&[&str]=&["disabled","not_allowed","busy","failed","expired"];

#[derive(Clone,Copy,Debug,PartialEq,Eq,Serialize,Deserialize)]
#[serde(rename_all="lowercase")]
pub enum Level{View,Control}
impl Level{
    pub fn as_str(self)->&'static str{match self{Level::View=>"view",Level::Control=>"control"}}
    pub fn parse(s:&str)->Option<Self>{match s{"view"=>Some(Level::View),"control"=>Some(Level::Control),_=>None}}
}

#[derive(Clone,Debug,Default,PartialEq,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Config{pub enabled:bool,#[serde(default)]pub phones:Vec<Grant>}
#[derive(Clone,Debug,PartialEq,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Grant{
    /// The phone's Ed25519 public key, 64 lowercase hex.
    pub ed25519:String,
    /// `added_at` of the Trusted phones entry the grant was made for.
    pub added_at:i64,
    pub level:Level,
    /// Sessions start without a confirmation on this PC. The internal trial has no confirmation
    /// dialog yet, so only unattended grants open sessions (R2 adds the dialog).
    pub unattended:bool,
}

pub fn path(dir:&Path)->PathBuf{dir.join("desk.json")}
fn mac_message(text:&str)->Vec<u8>{frame("pygg-sync desk v1",&[text.as_bytes()])}
#[derive(Serialize,Deserialize)]
struct Saved{state:String,tag:String}
/// The settings, and whether the file failed its checks (then everything is off).
pub fn load(dir:&Path,key:&[u8])->(Config,bool){
    let anchor=crate::trust::anchor_get(dir,"desk");
    let Ok(bytes)=std::fs::read(path(dir))else{return (Config::default(),anchor.is_some())};
    let parsed=(||{
        let s:Saved=serde_json::from_slice(&bytes).ok()?;
        let tag=crate::trust::hex(&s.tag)?;
        if !pygg_sync_e2ee::mac_ok(key,&mac_message(&s.state),&tag){return None;}
        if anchor.as_deref().is_some_and(|a|a!=crate::trust::digest(&s.state)){return None;}
        let c:Config=serde_json::from_str(&s.state).ok()?;
        (c.phones.len()<=crate::trust::MAX_PHONES).then_some(c)
    })();
    match parsed{Some(c)=>(c,false),None=>(Config::default(),true)}
}
pub fn save(dir:&Path,key:&[u8],c:&Config)->anyhow::Result<()>{
    anyhow::ensure!(c.phones.len()<=crate::trust::MAX_PHONES,"too many phones");
    let state=serde_json::to_string(c)?;
    let body=serde_json::to_vec(&Saved{tag:to_hex(&pygg_sync_e2ee::mac(key,&mac_message(&state))),state:state.clone()})?;
    let tmp=dir.join("desk.json.tmp");std::fs::write(&tmp,body)?;std::fs::rename(&tmp,path(dir))?;
    crate::trust::anchor_set(dir,"desk",&crate::trust::digest(&state))
}

/// May this phone open a session at `want`? Err is one of [`ERRORS`].
pub fn decide(c:&Config,trust:&crate::trust::State,phone_ed:&str,want:Level)->Result<(),&'static str>{
    if !c.enabled{return Err("disabled");}
    let ed=phone_ed.to_ascii_lowercase();
    let Some(p)=trust.phones.iter().find(|p|p.ed25519.to_ascii_lowercase()==ed)else{return Err("not_allowed")};
    let Some(g)=c.phones.iter().find(|g|g.ed25519==ed&&g.added_at==p.added_at)else{return Err("not_allowed")};
    // `control` is never implied by `view`.
    if want==Level::Control&&g.level!=Level::Control{return Err("not_allowed");}
    if !g.unattended{return Err("not_allowed");}
    Ok(())
}

#[derive(Clone,Copy,Debug,PartialEq,Eq)]
pub enum Side{
    /// The phone's offer: it receives video.
    Offer,
    /// The PC's answer: it sends video.
    Answer,
}
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct Sdp{pub fingerprint:[u8;32],pub ufrag:String}

/// One strict reading of an SDP (round 9 item 2, round 11 item 2). Every session has exactly two
/// sections, both in one BUNDLE: the video (H.264 and RTX only, the side's direction) and one
/// active SCTP data channel section (the helper decides what the channels may do from `perm`).
/// ICE credentials, fingerprint and DTLS role appear once per section and agree. Anything
/// unexpected is refused.
pub fn check_sdp(text:&str,side:Side)->Result<Sdp,&'static str>{
    if text.is_empty()||text.len()>MAX_SDP{return Err("size");}
    if !text.bytes().all(|b|b==b'\r'||b==b'\n'||(0x20..0x7f).contains(&b)){return Err("characters");}
    let lines:Vec<&str>=text.split('\n').map(|l|l.strip_suffix('\r').unwrap_or(l)).filter(|l|!l.is_empty()).collect();
    if lines.first()!=Some(&"v=0"){return Err("version");}
    let mut sections:Vec<Vec<&str>>=vec![vec![]];
    for l in &lines{
        if l.starts_with("m="){sections.push(vec![*l]);}else if let Some(s)=sections.last_mut(){s.push(*l);}
    }
    let session=&sections[0];
    let media=&sections[1..];
    let is_video=|s:&Vec<&str>|s[0].starts_with("m=video ");
    let is_app=|s:&Vec<&str>|{
        let p:Vec<&str>=s[0].split(' ').collect();
        // Port: 1-5 ASCII digits, 1..=65535 (the phone reads it the same way; round 12, item 9).
        let port_ok=!p.get(1).is_none_or(|v|v.is_empty()||v.len()>5||!v.bytes().all(|b|b.is_ascii_digit()))&&p[1].parse::<u32>().is_ok_and(|n|(1..=65535).contains(&n));
        p.len()==4&&p[0]=="m=application"&&port_ok&&p[2]=="UDP/DTLS/SCTP"&&p[3]=="webrtc-datachannel"
    };
    if media.len()!=2||media.iter().filter(|s|is_video(s)).count()!=1||media.iter().filter(|s|is_app(s)).count()!=1{return Err("media");}
    let video=media.iter().find(|s|is_video(s)).ok_or("media")?;
    let app=media.iter().find(|s|is_app(s)).ok_or("media")?;
    // Transport and media attributes belong to the sections only.
    let per_section=["a=fingerprint:","a=ice-ufrag:","a=ice-pwd:","a=setup:","a=mid:","a=sctp","a=rtpmap:","a=sendrecv","a=sendonly","a=recvonly","a=inactive"];
    if session.iter().any(|l|per_section.iter().any(|p|l.starts_with(p))){return Err("attribute");}
    if lines.iter().any(|l|l.starts_with("a=sctpmap")||l.starts_with("a=ice-options:")&&l.contains("renomination")){return Err("attribute");}
    let one=|s:&Vec<&str>,prefix:&str|->Result<String,()>{
        let v:Vec<&str>=s.iter().filter_map(|l|l.strip_prefix(prefix)).collect();
        if v.len()==1{Ok(v[0].to_string())}else{Err(())}
    };
    let mut mids=vec![];
    let (mut fp,mut ufrag,mut pwd,mut setup)=(None::<String>,None::<String>,None::<String>,None::<String>);
    for s in media{
        mids.push(one(s,"a=mid:").map_err(|_|"bundle")?);
        let f=one(s,"a=fingerprint:").map_err(|_|"fingerprint")?;
        let u=one(s,"a=ice-ufrag:").map_err(|_|"ice")?;
        let p=one(s,"a=ice-pwd:").map_err(|_|"ice")?;
        let st=one(s,"a=setup:").map_err(|_|"setup")?;
        // The same transport in both sections (they are bundled).
        if fp.as_ref().is_some_and(|x|*x!=f){return Err("fingerprint");}
        if ufrag.as_ref().is_some_and(|x|*x!=u)||pwd.as_ref().is_some_and(|x|*x!=p){return Err("ice");}
        if setup.as_ref().is_some_and(|x|*x!=st){return Err("setup");}
        fp=Some(f);ufrag=Some(u);pwd=Some(p);setup=Some(st);
    }
    // One BUNDLE group holding exactly both sections.
    let groups:Vec<&str>=session.iter().filter_map(|l|l.strip_prefix("a=group:")).collect();
    if groups.len()!=1{return Err("bundle");}
    let g:Vec<&str>=groups[0].split(' ').collect();
    if g.first()!=Some(&"BUNDLE")||g.len()!=3||mids[0]==mids[1]||!mids.iter().all(|m|g[1..].contains(&m.as_str())){return Err("bundle");}
    // Video: H.264 (and its RTX) only, the expected direction.
    let mut h264=false;
    for l in video.iter(){
        if let Some(r)=l.strip_prefix("a=rtpmap:"){
            let name=r.split_once(' ').map(|(_,c)|c).unwrap_or("").split('/').next().unwrap_or("");
            match name.to_ascii_uppercase().as_str(){"H264"=>h264=true,"RTX"=>{},_=>return Err("codec")}
        }
        if l.starts_with("a=sctp"){return Err("attribute");}
    }
    if !h264{return Err("codec");}
    let dirs:Vec<&str>=video.iter().filter(|l|matches!(**l,"a=sendrecv"|"a=sendonly"|"a=recvonly"|"a=inactive")).map(|l|&l[2..]).collect();
    let want=match side{Side::Offer=>"recvonly",Side::Answer=>"sendonly"};
    if dirs.len()!=1||dirs[0]!=want{return Err("direction");}
    // Data channels: one SCTP port, no media.
    if app.iter().filter(|l|l.starts_with("a=sctp-port:")).count()!=1{return Err("attribute");}
    if app.iter().any(|l|l.starts_with("a=rtpmap:")||matches!(*l,"a=sendrecv"|"a=sendonly"|"a=recvonly"|"a=inactive")){return Err("attribute");}
    let setup=setup.ok_or("setup")?;
    let setup_ok=match side{Side::Offer=>matches!(setup.as_str(),"actpass"|"active"|"passive"),Side::Answer=>matches!(setup.as_str(),"active"|"passive")};
    if !setup_ok{return Err("setup");}
    let u=ufrag.ok_or("ice")?;
    if u.len()<4||u.len()>256||!u.bytes().all(|b|b.is_ascii_alphanumeric()||b==b'+'||b==b'/'){return Err("ice");}
    let f=fp.ok_or("fingerprint")?;
    let (hash,value)=f.split_once(' ').ok_or("fingerprint")?;
    if !hash.eq_ignore_ascii_case("sha-256"){return Err("fingerprint");}
    let bytes:Vec<u8>=value.trim().split(':').map(|h|if h.len()==2{u8::from_str_radix(h,16).ok()}else{None}).collect::<Option<_>>().ok_or("fingerprint")?;
    let fingerprint:[u8;32]=bytes.try_into().map_err(|_|"fingerprint")?;
    Ok(Sdp{fingerprint,ufrag:u})
}

fn uuid16(s:&str)->Option<[u8;16]>{uuid::Uuid::parse_str(s).ok().filter(|u|u.hyphenated().to_string()==s).map(|u|*u.as_bytes())}

pub struct Binding<'a>{
    pub device:&'a str,pub session_id:&'a str,pub command_id:&'a str,
    pub phone_ed25519:&'a [u8;32],pub pc_ed25519:&'a [u8;32],
    pub perm:Level,pub expires_at:i64,pub offer:&'a str,pub answer:&'a str,
}
/// T (round 9, item 1): `frame()` fields, UUIDs as 16 raw bytes, times as i64 big-endian unix
/// milliseconds, `proto` as u32 big-endian, `perm` as ASCII. None if either SDP fails its check.
pub fn bind_message(b:&Binding)->Option<Vec<u8>>{
    let (d,s,c)=(uuid16(b.device)?,uuid16(b.session_id)?,uuid16(b.command_id)?);
    let o=check_sdp(b.offer,Side::Offer).ok()?;let a=check_sdp(b.answer,Side::Answer).ok()?;
    Some(frame(BIND_LABEL,&[&PROTO.to_be_bytes(),&d,&s,&c,b.phone_ed25519,b.pc_ed25519,b.perm.as_str().as_bytes(),&b.expires_at.to_be_bytes(),
        &sha256(b.offer.as_bytes()),&sha256(b.answer.as_bytes()),&o.fingerprint,&a.fingerprint,o.ufrag.as_bytes(),a.ufrag.as_bytes()]))
}

fn b64(d:&[u8])->String{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(d)}
/// The answer body the PC seals to the phone.
pub fn answer_body(signer:&pygg_sync_e2ee::Keys,b:&Binding)->Option<Value>{
    let msg=bind_message(b)?;
    Some(json!({"proto":PROTO,"sessionId":b.session_id,"answer":b.answer,"perm":b.perm.as_str(),"expiresAt":b.expires_at,"bindSig":b64(&signer.sign(&msg))}))
}
/// A refusal, also sealed and signed, so the phone only believes reasons this PC gave.
pub fn refusal_body(session_id:&str,error:&'static str)->Value{json!({"proto":PROTO,"sessionId":session_id,"error":error})}

/// The phone's side (reference for the app and `desk-phone`): check an opened answer against the
/// request it sent. Returns the answer SDP to hand to WebRTC.
pub fn verify_answer(device:&str,pc_ed25519:&[u8;32],phone_ed25519:&[u8;32],command_id:&str,session_id:&str,want:Level,offer:&str,body:&Value,now:i64)->Result<String,String>{
    if let Some(e)=body.get("error").and_then(Value::as_str){
        return if body["proto"]==json!(PROTO)&&body["sessionId"]==json!(session_id)&&ERRORS.contains(&e){Err(e.to_string())}else{Err("bad_reply".into())};
    }
    if body["proto"]!=json!(PROTO)||body["sessionId"]!=json!(session_id){return Err("bad_reply".into());}
    let perm=body["perm"].as_str().and_then(Level::parse).ok_or("bad_reply")?;
    // Never wider than asked for.
    if want==Level::View&&perm!=Level::View{return Err("bad_reply".into());}
    let expires_at=body["expiresAt"].as_i64().ok_or("bad_reply")?;
    if expires_at<=now||expires_at>now+SESSION_MS+120_000{return Err("bad_reply".into());}
    let answer=body["answer"].as_str().ok_or("bad_reply")?;
    let sig=body["bindSig"].as_str().and_then(|s|{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(s).ok()}).ok_or("bad_reply")?;
    let msg=bind_message(&Binding{device,session_id,command_id,phone_ed25519,pc_ed25519,perm,expires_at,offer,answer}).ok_or("bad_sdp")?;
    pygg_sync_e2ee::verify(pc_ed25519,&msg,&sig).map_err(|_|"bad_signature".to_string())?;
    Ok(answer.to_string())
}

/// The helper next to the agent executable. Fixed path, no PATH lookup.
pub fn helper_path()->Option<PathBuf>{
    let exe=std::env::current_exe().ok()?;
    let p=exe.parent()?.join(if cfg!(windows){"pygg-sync-desk.exe"}else{"pygg-sync-desk"});
    p.is_file().then_some(p)
}
/// SHA-256 the helper must have, fixed when the agent is built (`PYGG_DESK_HELPER_SHA256`).
/// Development builds without it run any helper and say so.
pub const HELPER_SHA256:Option<&str>=option_env!("PYGG_DESK_HELPER_SHA256");

/// Opens the helper for reading and refuses writers until the handle is dropped (Windows), so the
/// file checked is the file started. Returns the handle and the file's SHA-256.
pub fn hold_helper(p:&Path)->std::io::Result<(std::fs::File,[u8;32])>{
    use std::io::Read;
    let mut o=std::fs::OpenOptions::new();o.read(true);
    #[cfg(windows)]{use std::os::windows::fs::OpenOptionsExt;o.share_mode(1/*FILE_SHARE_READ*/);}
    let mut f=o.open(p)?;
    let mut h=sha2::Sha256::default();let mut buf=vec![0u8;1<<16];
    loop{let n=f.read(&mut buf)?;if n==0{break;}sha2::Digest::update(&mut h,&buf[..n]);}
    Ok((f,sha2::Digest::finalize(h).into()))
}
pub fn helper_trusted(digest:&[u8;32])->bool{
    match HELPER_SHA256{Some(want)=>to_hex(digest)==want.to_ascii_lowercase(),None=>true}
}

/// The unlock service (docs/remote-desktop/17), next to the agent until `unlock on` copies it into
/// Program Files. Its SHA-256 is fixed when the agent is built (`PYGG_DESK_SVC_SHA256`).
pub const SVC_SHA256:Option<&str>=option_env!("PYGG_DESK_SVC_SHA256");

/// Phones allowed to unlock this PC: the service's allow list (readable by everyone, written only
/// by administrators).
pub fn unlock_allowed()->Vec<String>{
    let pf=program_files();
    let p=PathBuf::from(pf).join("Pygg Sync").join("Desk").join("unlock.json");
    std::fs::read_to_string(p).ok().and_then(|s|serde_json::from_str::<Value>(&s).ok())
        .and_then(|v|v["phones"].as_array().map(|a|a.iter().filter_map(|x|x.as_str().map(str::to_string)).collect())).unwrap_or_default()
}

/// Program Files from the known-folder API, as the unlock service resolves it (not the environment).
#[cfg(windows)]
fn program_files()->PathBuf{
    use windows_sys::Win32::UI::Shell::{FOLDERID_ProgramFiles,SHGetKnownFolderPath};
    let mut p:windows_sys::core::PWSTR=std::ptr::null_mut();
    // SAFETY: Windows allocates the string; it is copied, then freed.
    unsafe{
        if SHGetKnownFolderPath(&FOLDERID_ProgramFiles,0,std::ptr::null_mut(),&mut p)==0&&!p.is_null(){
            let mut n=0;while *p.add(n)!=0{n+=1;}
            let s=String::from_utf16_lossy(std::slice::from_raw_parts(p,n));
            windows_sys::Win32::System::Com::CoTaskMemFree(p as *const _);
            return PathBuf::from(s);
        }
        if !p.is_null(){windows_sys::Win32::System::Com::CoTaskMemFree(p as *const _);}
    }
    PathBuf::from(r"C:\Program Files")
}
#[cfg(not(windows))]
fn program_files()->PathBuf{PathBuf::from("/nonexistent")}

/// Runs the unlock service's `install`/`uninstall` elevated: Windows asks on this PC (UAC).
fn unlock_setup(args:&[&str])->anyhow::Result<()>{
    use anyhow::{bail,Context};
    if !cfg!(windows){bail!("unlocking is Windows only");}
    let exe=std::env::current_exe()?;
    let svc=exe.parent().context("agent folder")?.join("pygg-sync-desk-svc.exe");
    // Held open (no writers) while the elevated copy runs, so the file checked is the file installed.
    let (_hold,digest)=hold_helper(&svc).with_context(||format!("{} is missing",svc.display()))?;
    match SVC_SHA256{
        Some(want)=>if to_hex(&digest)!=want.to_ascii_lowercase(){bail!("{} is not the expected build",svc.display());},
        // Release builds never run an unpinned file as administrator.
        None=>if !cfg!(debug_assertions){bail!("this agent was built without PYGG_DESK_SVC_SHA256: refusing to install the unlock service");},
    }
    let q=|s:&str|s.replace('\'',"''");
    let ps=format!("try{{exit (Start-Process -FilePath '{}' -ArgumentList '{}' -Verb RunAs -Wait -PassThru -WindowStyle Hidden).ExitCode}}catch{{exit 6}}",q(&svc.display().to_string()),q(&args.join(" ")));
    let st=std::process::Command::new("powershell.exe").args(["-NoProfile","-NonInteractive","-Command",&ps]).status()?;
    match st.code(){
        Some(0)=>Ok(()),
        Some(3)=>bail!("administrator rights are needed"),
        Some(6)=>bail!("cancelled on this PC (Windows did not get permission)"),
        c=>bail!("the unlock service setup failed ({c:?}); see %ProgramFiles%\\Pygg Sync\\Desk\\setup.log"),
    }
}

/// Phone key from its hex form (the signed command's `viewer`).
pub fn phone_key(hex:&str)->Option<[u8;32]>{hex32(hex)}

/// Seconds or milliseconds since 1970 as "YYYY-MM-DD" (UTC), for telling phones apart.
fn chrono_like(t:i64)->String{
    let secs=if t>100_000_000_000{t/1000}else{t};
    let days=secs.div_euclid(86_400);
    // Civil date from days (Howard Hinnant's algorithm).
    let z=days+719_468;let era=z.div_euclid(146_097);let doe=z-era*146_097;
    let yoe=(doe-doe/1460+doe/36_524-doe/146_096)/365;let doy=doe-(365*yoe+yoe/4-yoe/100);
    let mp=(5*doy+2)/153;let d=doy-(153*mp+2)/5+1;let mo=if mp<10{mp+3}else{mp-9};let y=yoe+era*400+i64::from(mo<=2);
    format!("{y:04}-{mo:02}-{d:02}")
}

/// `pygg-sync desk ...` (internal trial; the desktop app takes this over in R2):
/// `status`, `on`, `off`, `allow <phone> view|control`, `revoke <phone>`. `<phone>` is a
/// Trusted phones id, the start of its name, or the start of its Ed25519 key. `allow` grants
/// unattended access (no confirmation dialog on this PC yet).
pub fn command(dir:&Path,args:&[&str])->anyhow::Result<Value>{
    use anyhow::{bail,Context};
    let (_,key)=crate::trust::vault_secrets().context("the OS credential store is not available")?;
    let crate::trust::Loaded::Ok(trust)=crate::trust::load(dir,&key)else{bail!("pair a phone first (Trusted phones)")};
    let find=|who:&str|->anyhow::Result<crate::trust::Phone>{
        let w=who.to_lowercase();
        let m:Vec<&crate::trust::Phone>=trust.phones.iter().filter(|p|p.id==who||p.name.to_lowercase().starts_with(&w)||(w.len()>=8&&p.ed25519.starts_with(&w))).collect();
        match m.as_slice(){[p]=>Ok((*p).clone()),[]=>bail!("no trusted phone matches {who:?}"),_=>{
            // Same-named phones (emulators, a phone paired twice): list them so one can be picked by id.
            let list:Vec<String>=m.iter().map(|p|format!("  {}  {}  key {}…  paired {}",p.id,p.name,&p.ed25519[..p.ed25519.len().min(12)],
                chrono_like(p.added_at))).collect();
            bail!("{who:?} matches more than one phone; use the id:
{}",list.join("
"))
        }}
    };
    let (mut c,tampered)=load(dir,&key);
    // Every change also drops grants whose phone was removed or paired again (they no longer count anyway).
    if !(args.is_empty()||args==["status"]){
        c.phones.retain(|g|trust.phones.iter().any(|p|p.ed25519.to_ascii_lowercase()==g.ed25519&&p.added_at==g.added_at));
    }
    match args{
        []|["status"]=>{}
        ["on"]=>{c.enabled=true;save(dir,&key,&c)?;}
        ["off"]=>{c.enabled=false;save(dir,&key,&c)?;}
        ["allow",who,level]=>{
            let p=find(who)?;let level=Level::parse(level).context("level must be view or control")?;
            c.phones.retain(|g|g.ed25519!=p.ed25519.to_ascii_lowercase());
            c.phones.push(Grant{ed25519:p.ed25519.to_ascii_lowercase(),added_at:p.added_at,level,unattended:true});
            save(dir,&key,&c)?;
        }
        ["revoke",who]=>{let p=find(who)?;c.phones.retain(|g|g.ed25519!=p.ed25519.to_ascii_lowercase());save(dir,&key,&c)?;}
        // Unlocking the locked PC (docs/remote-desktop/17): a separate, administrator-only step.
        ["unlock","on",who]=>{
            let p=find(who)?;let k=p.ed25519.to_ascii_lowercase();
            if !c.phones.iter().any(|g|g.ed25519==k&&g.level==Level::Control){bail!("allow this phone to control the PC first (desk allow {who} control)");}
            unlock_setup(&["install","--phone",&k])?;
        }
        ["unlock","off",who]=>{let p=find(who)?;unlock_setup(&["uninstall","--phone",&p.ed25519.to_ascii_lowercase()])?;}
        ["unlock","off"]=>unlock_setup(&["uninstall"])?,
        _=>bail!("usage: pygg-sync desk [status|on|off|allow <phone> view|control|revoke <phone>|unlock on <phone>|unlock off [<phone>]]"),
    }
    let (c,_)=if args.is_empty()||args==["status"]{(c,tampered)}else{load(dir,&key)};
    let unlock_list=unlock_allowed();
    let phones:Vec<Value>=c.phones.iter().map(|g|{
        let p=trust.phones.iter().find(|p|p.ed25519.to_ascii_lowercase()==g.ed25519);
        let valid=p.is_some_and(|p|p.added_at==g.added_at);
        json!({"name":p.map(|p|p.name.clone()),"id":p.map(|p|p.id.clone()),"level":g.level.as_str(),"unattended":g.unattended,"valid":valid,
            "unlock":unlock_list.contains(&g.ed25519)})
    }).collect();
    Ok(json!({"remoteDesktop":c.enabled,"phones":phones,"settingsRejected":tampered&&(args.is_empty()||args==["status"])}))
}

#[cfg(test)]
mod tests{
    use super::*;
    const DEV:&str="0b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10";
    const FP_A:&str="AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99";
    const FP_B:&str="11:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99";
    fn sdp(dir:&str,setup:&str,fp:&str,ufrag:&str)->String{
        format!("v=0\r\no=str0m-1 1 2 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\r\na=group:BUNDLE v0 d1\r\na=msid-semantic: WMS\r\nm=video 9 UDP/TLS/RTP/SAVPF 96 97\r\nc=IN IP4 0.0.0.0\r\na=candidate:1 1 udp 2130706431 192.168.1.2 50000 typ host\r\na=ice-ufrag:{ufrag}\r\na=ice-pwd:abcdefghijklmnopqrstuvwx\r\na=ice-options:trickle\r\na=fingerprint:sha-256 {fp}\r\na=setup:{setup}\r\na=mid:v0\r\na={dir}\r\na=rtcp-mux\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 profile-level-id=42e01f;packetization-mode=1\r\na=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\na=ice-ufrag:{ufrag}\r\na=ice-pwd:abcdefghijklmnopqrstuvwx\r\na=fingerprint:sha-256 {fp}\r\na=setup:{setup}\r\na=mid:d1\r\na=sctp-port:5000\r\na=max-message-size:262144\r\n")
    }
    fn offer()->String{sdp("recvonly","actpass",FP_A,"Ph0n")}
    fn answer()->String{sdp("sendonly","passive",FP_B,"Pc00")}

    #[test]fn accepts_a_normal_pair(){
        let o=check_sdp(&offer(),Side::Offer).unwrap();assert_eq!(o.fingerprint[0],0xAA);assert_eq!(o.ufrag,"Ph0n");
        assert_eq!(check_sdp(&answer(),Side::Answer).unwrap().fingerprint[0],0x11);
    }
    #[test]fn refuses_downgrades_and_extras(){
        let o=offer();
        let cases:Vec<(String,&str)>=vec![
            (o.replace("sha-256","sha-1"),"fingerprint"),
            (o.replace("a=fingerprint:sha-256 ","a=fingerprint:sha-256 ").replace("a=setup:",&format!("a=fingerprint:sha-256 {FP_B}\r\na=setup:")),"fingerprint"),
            (o.replace(&format!("a=fingerprint:sha-256 {FP_A}\r\n"),""),"fingerprint"),
            (o.replace(&FP_A[..5],"ZZ:BB"),"fingerprint"),
            (o.replace("a=recvonly","a=sendrecv"),"direction"),
            (format!("{o}m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"),"media"),
            (format!("{o}m=video 9 UDP/TLS/RTP/SAVPF 96\r\n"),"media"),
            (o.replace("m=video","m=audio"),"media"),
            (o.replace("H264/90000","VP8/90000"),"codec"),
            (o.replace("a=ice-ufrag:Ph0n\r\n",""),"ice"),
            (o.replace("a=ice-ufrag:Ph0n","a=ice-ufrag:Ph0n\r\na=ice-ufrag:Ph0m"),"ice"),
            (o.replace("a=setup:actpass","a=setup:holdconn"),"setup"),
            (o.replace("s=-","s=\u{1}"),"characters"),
            (format!("{o}a=x:{}\r\n","y".repeat(MAX_SDP)),"size"),
            // Round 11: the two bundled sections must describe one transport.
            (o.replacen(&format!("a=fingerprint:sha-256 {FP_A}"),&format!("a=fingerprint:sha-256 {FP_B}"),1),"fingerprint"),
            (o.replacen("a=ice-ufrag:Ph0n","a=ice-ufrag:Ph1n",1),"ice"),
            (o.replacen("a=setup:actpass","a=setup:active",1),"setup"),
            (o.replace("a=group:BUNDLE v0 d1\r\n",""),"bundle"),
            (o.replace("a=group:BUNDLE v0 d1","a=group:BUNDLE v0"),"bundle"),
            (o.replace("a=mid:d1","a=mid:v0"),"bundle"),
            (o.replace("m=application 9 ","m=application 0 "),"media"),
            (o.replace("a=sctp-port:5000\r\n",""),"attribute"),
            (o.replace("a=sctp-port:5000","a=sctp-port:5000\r\na=sendrecv"),"attribute"),
            (o.replace("t=0 0\r\n","t=0 0\r\na=fingerprint:sha-256 00:11\r\n"),"attribute"),
            (o.replace("a=sctp-port:5000","a=sctpmap:5000 webrtc-datachannel 1024"),"attribute"),
        ];
        for (text,why) in cases{assert_eq!(check_sdp(&text,Side::Offer).unwrap_err(),why,"{why}");}
        assert_eq!(check_sdp(&answer().replace("a=setup:passive","a=setup:actpass"),Side::Answer).unwrap_err(),"setup","an answer must pick a role");
        assert_eq!(check_sdp(&offer(),Side::Answer).unwrap_err(),"direction");
    }
    fn trust_with(ed:&str,added_at:i64)->crate::trust::State{
        serde_json::from_value(json!({"required":true,"epoch":1,"phones":[{"id":"p1","name":"Phone","x25519":"11".repeat(32),"ed25519":ed,"addedAt":added_at}]})).unwrap()
    }
    #[test]fn permissions(){
        let ed="ab".repeat(32);let t=trust_with(&ed,5);
        let grant=|level,unattended,added_at|Config{enabled:true,phones:vec![Grant{ed25519:ed.clone(),added_at,level,unattended}]};
        assert_eq!(decide(&Config::default(),&t,&ed,Level::View),Err("disabled"));
        assert_eq!(decide(&grant(Level::View,true,5),&t,&ed,Level::View),Ok(()));
        assert_eq!(decide(&grant(Level::View,true,5),&t,&ed,Level::Control),Err("not_allowed"),"control is never implied by view");
        assert_eq!(decide(&grant(Level::Control,true,5),&t,&ed,Level::View),Ok(()));
        assert_eq!(decide(&grant(Level::View,false,5),&t,&ed,Level::View),Err("not_allowed"),"no confirmation dialog yet");
        assert_eq!(decide(&grant(Level::View,true,4),&t,&ed,Level::View),Err("not_allowed"),"paired again: the old grant does not count");
        assert_eq!(decide(&grant(Level::View,true,5),&t,&"cd".repeat(32),Level::View),Err("not_allowed"));
        assert_eq!(decide(&grant(Level::View,true,5),&trust_with(&"cd".repeat(32),5),&ed,Level::View),Err("not_allowed"),"removed from Trusted phones");
    }
    #[test]fn settings_file_is_tagged_and_anchored(){
        let dir=tempfile::tempdir().unwrap();let key=[7u8;32];
        assert_eq!(load(dir.path(),&key),(Config::default(),false));
        let on=Config{enabled:true,phones:vec![Grant{ed25519:"ab".repeat(32),added_at:5,level:Level::View,unattended:true}]};
        save(dir.path(),&key,&Config{enabled:true,phones:vec![]}).unwrap();
        let older=std::fs::read(path(dir.path())).unwrap();
        save(dir.path(),&key,&on).unwrap();
        assert_eq!(load(dir.path(),&key),(on.clone(),false));
        assert_eq!(load(dir.path(),&[8u8;32]).1,true,"wrong key");
        std::fs::write(path(dir.path()),&older).unwrap();
        assert_eq!(load(dir.path(),&key),(Config::default(),true),"an older copy put back reads as off");
        std::fs::remove_file(path(dir.path())).unwrap();
        assert_eq!(load(dir.path(),&key),(Config::default(),true),"deleted after saving: off and reported");
    }
    /// The shared vector for the app's Dart port (`tests/fixtures/desk-vectors.json`): fixed keys,
    /// so Ed25519 signatures are reproducible. `PYGG_WRITE_VECTORS=1` rewrites the file.
    #[test]fn shared_vectors(){
        let pc=pygg_sync_e2ee::Keys::from_bytes(&[7u8;64]).unwrap();let phone=pygg_sync_e2ee::Keys::from_bytes(&[9u8;64]).unwrap();
        let (pc_ed,ph_ed)=(pc.public().ed25519,phone.public().ed25519);
        let (cmd,sess)=("6f1c2a3b-4d5e-4f60-8a1b-2c3d4e5f6071","7a2b3c4d-5e6f-4071-9b2c-3d4e5f607182");
        let (o,a)=(offer(),answer());let now=1_800_000_000_000i64;let exp=now+SESSION_MS;
        let b=Binding{device:DEV,session_id:sess,command_id:cmd,phone_ed25519:&ph_ed,pc_ed25519:&pc_ed,perm:Level::View,expires_at:exp,offer:&o,answer:&a};
        let body=answer_body(&pc,&b).unwrap();
        let mut sdp_cases=vec![json!({"side":"offer","sdp":o,"ok":true}),json!({"side":"answer","sdp":a,"ok":true})];
        for (text,why) in [(o.replace("sha-256","sha-1"),"fingerprint"),(o.replace("a=recvonly","a=sendrecv"),"direction"),(format!("{o}m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"),"media"),
            (o.replace("H264/90000","VP8/90000"),"codec"),(o.replace("a=ice-ufrag:Ph0n\r\n",""),"ice"),(o.replace("a=setup:actpass","a=setup:holdconn"),"setup"),
            (o.replace("a=setup:",&format!("a=fingerprint:sha-256 {FP_B}\r\na=setup:")),"fingerprint"),(o.replace("s=-","s=\u{1}"),"characters"),
            (o.replacen(&format!("a=fingerprint:sha-256 {FP_A}"),&format!("a=fingerprint:sha-256 {FP_B}"),1),"fingerprint"),(o.replacen("a=ice-ufrag:Ph0n","a=ice-ufrag:Ph1n",1),"ice"),
            (o.replacen("a=setup:actpass","a=setup:active",1),"setup"),(o.replace("a=group:BUNDLE v0 d1","a=group:BUNDLE v0"),"bundle"),(o.replace("a=mid:d1","a=mid:v0"),"bundle"),
            (o.replace("m=application 9 ","m=application 0 "),"media"),(o.replace("a=sctp-port:5000\r\n",""),"attribute"),(o.replace("t=0 0\r\n","t=0 0\r\na=fingerprint:sha-256 00:11\r\n"),"attribute"),
            (o.replace("m=application 9 ","m=application -1 "),"media"),(o.replace("m=application 9 ","m=application +9 "),"media"),(o.replace("m=application 9 ","m=application 65536 "),"media"),
            (format!("{o}m=video 9 UDP/TLS/RTP/SAVPF 96\r\n"),"media")]{
            assert_eq!(check_sdp(&text,Side::Offer).unwrap_err(),why);
            sdp_cases.push(json!({"side":"offer","sdp":text,"ok":false,"error":why}));
        }
        sdp_cases.push(json!({"side":"answer","sdp":a.replace("a=setup:passive","a=setup:actpass"),"ok":false,"error":"setup"}));
        sdp_cases.push(json!({"side":"answer","sdp":o,"ok":false,"error":"direction"}));
        let v=json!({"device":DEV,"sessionId":sess,"commandId":cmd,"pcEd25519":to_hex(&pc_ed),"phoneEd25519":to_hex(&ph_ed),"perm":"view","now":now,"expiresAt":exp,
            "offer":o,"answer":a,"bindMessage":to_hex(&bind_message(&b).unwrap()),"body":body,"refusal":refusal_body(sess,"busy"),"sdpCases":sdp_cases});
        let path=std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/desk-vectors.json");
        let text=serde_json::to_string_pretty(&v).unwrap()+"\n";
        if std::env::var_os("PYGG_WRITE_VECTORS").is_some(){std::fs::write(&path,&text).unwrap();}
        assert_eq!(std::fs::read_to_string(&path).unwrap().replace("\r\n","\n"),text,"desk-vectors.json is stale: run with PYGG_WRITE_VECTORS=1");
    }
    #[test]fn binding_round_trip_and_tamper(){
        let pc=pygg_sync_e2ee::Keys::generate();let phone=pygg_sync_e2ee::Keys::generate();
        let (pc_ed,ph_ed)=(pc.public().ed25519,phone.public().ed25519);
        let (cmd,sess)=(uuid::Uuid::new_v4().to_string(),uuid::Uuid::new_v4().to_string());
        let (o,a)=(offer(),answer());let now=1_800_000_000_000;let exp=now+SESSION_MS;
        let b=Binding{device:DEV,session_id:&sess,command_id:&cmd,phone_ed25519:&ph_ed,pc_ed25519:&pc_ed,perm:Level::View,expires_at:exp,offer:&o,answer:&a};
        let body=answer_body(&pc,&b).unwrap();
        assert_eq!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&o,&body,now).unwrap(),a);
        // Another offer than the one sent, another session, a wider permission, another PC key: refused.
        assert!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&sdp("recvonly","actpass",FP_B,"Ph0n"),&body,now).is_err());
        assert!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&uuid::Uuid::new_v4().to_string(),Level::View,&o,&body,now).is_err());
        assert!(verify_answer(DEV,&ph_ed,&ph_ed,&cmd,&sess,Level::View,&o,&body,now).is_err());
        let mut wider=body.clone();wider["perm"]=json!("control");
        assert!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&o,&wider,now).is_err());
        let mut swapped=body.clone();swapped["answer"]=json!(sdp("sendonly","passive",FP_A,"Pc00"));
        assert_eq!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&o,&swapped,now).unwrap_err(),"bad_signature","another PC certificate");
        assert!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&o,&body,exp+1).is_err(),"expired");
        assert_eq!(verify_answer(DEV,&pc_ed,&ph_ed,&cmd,&sess,Level::View,&o,&refusal_body(&sess,"busy"),now).unwrap_err(),"busy");
    }
}

#[cfg(test)]
mod date_tests{
    #[test]
    fn dates(){
        assert_eq!(super::chrono_like(0),"1970-01-01");
        assert_eq!(super::chrono_like(1_764_720_000),"2025-12-03");
        assert_eq!(super::chrono_like(1_764_720_000_000),"2025-12-03","milliseconds too");
        assert_eq!(super::chrono_like(951_782_400),"2000-02-29");
    }
}
