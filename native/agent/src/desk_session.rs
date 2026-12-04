//! Remote desktop sessions on this PC (docs/remote-desktop/10 §7): one helper process per session,
//! driven over stdin/stdout with one JSON object per line.
//!
//! agent → helper: `{"open":{sessionId, perm, offer, turn:{urls,username,password}|null, sessionMs}}`,
//! later `{"stop":{}}`. helper → agent: `{"answer":"<SDP>"}` or `{"error":"..."}`, then
//! `{"state":"connected"|"closed", "path":..., "reason":...}`.
use crate::desk::{self,Binding,Level,Side};
use crate::signed::Runtime;
use serde_json::{json,Value};
use std::sync::{Arc,Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt,AsyncWriteExt,BufReader};

struct Live{phone:[u8;32],session_id:String,stop:tokio::sync::watch::Sender<bool>}
type Lines=tokio::io::Lines<BufReader<tokio::process::ChildStdout>>;
/// A helper started ahead of time with sockets, STUN and TURN done (R1d-3b setup time): an
/// offer then only needs the answer. Kept while Remote Desktop is on and no session runs.
struct Warm{child:tokio::process::Child,stdin:tokio::process::ChildStdin,lines:Lines,born:std::time::Instant,turn_exp:i64}
/// A warm helper is replaced after this long, and before its TURN credential gets close to expiry.
const WARM_MAX:Duration=Duration::from_secs(30*60);

pub struct OpenRequest{pub command_id:String,pub session_id:String,pub perm:Level,pub offer:String,pub viewer:[u8;32]}

/// At most one session at a time on this PC.
#[derive(Clone,Default)]
pub struct Manager{live:Arc<Mutex<Option<Live>>>,turn:Arc<Mutex<Option<(Value,i64)>>>,
    /// Last TURN fetch attempt (ms), so a failing relay is asked at most every 5 minutes.
    turn_tried:Arc<std::sync::atomic::AtomicI64>,
    warm:Arc<tokio::sync::Mutex<Option<Warm>>>}

fn short(id:&str)->&str{id.get(..8).unwrap_or(id)}

impl Manager{
    /// The body to seal for the phone: an answer, or a refusal with one of [`desk::ERRORS`].
    pub async fn open(&self,rt:Arc<Runtime>,client:&reqwest::Client,relay:&reqwest::Url,token:&str,req:OpenRequest,now:i64)->(Value,Option<&'static str>){
        match self.try_open(rt,client,relay,token,&req,now).await{
            Ok(body)=>(body,None),
            Err(e)=>{eprintln!("remote desktop: refused session {} ({e})",short(&req.session_id));(desk::refusal_body(&req.session_id,e),Some(e))}
        }
    }
    /// `desk.close` from the phone that holds the session, for that session only.
    pub fn close(&self,session_id:&str,viewer:&[u8;32]){
        if let Ok(g)=self.live.lock(){
            if let Some(l)=g.as_ref().filter(|l|l.session_id==session_id&&&l.phone==viewer){let _=l.stop.send(true);}
        }
    }
    pub fn active(&self)->bool{self.live.lock().map(|g|g.is_some()).unwrap_or(false)}

    async fn try_open(&self,rt:Arc<Runtime>,client:&reqwest::Client,relay:&reqwest::Url,token:&str,req:&OpenRequest,now:i64)->Result<Value,&'static str>{
        let t0=std::time::Instant::now();
        let ms=|t:std::time::Instant|t.elapsed().as_millis() as u64;
        rt.desk_allows(&req.viewer,req.perm)?;
        desk::check_sdp(&req.offer,Side::Offer).map_err(|_|"failed")?;
        // A new session from the same phone replaces its old one; another phone has to wait.
        {
            let mut g=self.live.lock().map_err(|_|"failed")?;
            if let Some(l)=g.as_ref(){
                if l.phone!=req.viewer{return Err("busy");}
                let _=l.stop.send(true);*g=None;
            }
        }
        let turn=self.turn(client,relay,token,now).await;
        let t_turn=ms(t0);
        // A warm helper if one is ready, else start one now.
        let warm=self.warm.lock().await.take().and_then(|mut w|w.child.try_wait().ok().flatten().is_none().then_some(w));
        let (was_warm,(mut child,mut stdin,mut lines))=match warm{
            Some(w)=>(true,(w.child,w.stdin,w.lines)),
            None=>(false,spawn_helper()?),
        };
        let t_spawn=ms(t0);
        let open=json!({"open":{"sessionId":req.session_id,"perm":req.perm.as_str(),"offer":req.offer,"turn":if was_warm{Value::Null}else{turn.clone().unwrap_or(Value::Null)},"sessionMs":desk::SESSION_MS}});
        stdin.write_all(format!("{open}\n").as_bytes()).await.map_err(|_|"failed")?;
        let (answer,helper_timing)=tokio::time::timeout(Duration::from_secs(10),async{
            loop{
                let line=lines.next_line().await.ok()??;
                if line.len()>2*desk::MAX_SDP{return None;}
                let v:Value=serde_json::from_str(&line).ok()?;
                if let Some(a)=v.get("answer").and_then(Value::as_str){return Some((a.to_string(),v.get("timing").filter(|t|t.is_object()).cloned()));}
                if v.get("error").is_some(){return None;}
            }
        }).await.ok().flatten().ok_or("failed")?;
        let t_answer=ms(t0);
        desk::check_sdp(&answer,Side::Answer).map_err(|e|{eprintln!("remote desktop: helper answer refused ({e})");"failed"})?;
        let expires_at=now+desk::SESSION_MS;
        let pc=rt.keys().public().ed25519;
        let body=desk::answer_body(rt.keys(),&Binding{device:rt.device(),session_id:&req.session_id,command_id:&req.command_id,phone_ed25519:&req.viewer,
            pc_ed25519:&pc,perm:req.perm,expires_at,offer:&req.offer,answer:&answer}).ok_or("failed")?;
        // Setup timings for the phone's measurements (not part of the signed binding).
        let mut body=body;
        body["timing"]=json!({"receivedAt":now,"turnMs":t_turn,"spawnMs":t_spawn,"answerMs":t_answer,"signedMs":ms(t0),"turnCached":turn.is_some()&&t_turn<50,"warm":was_warm,"helper":helper_timing});
        let (tx,rx)=tokio::sync::watch::channel(false);
        {
            let mut g=self.live.lock().map_err(|_|"failed")?;
            if g.as_ref().is_some_and(|l|l.phone!=req.viewer){return Err("busy");}
            if let Some(l)=g.take(){let _=l.stop.send(true);}
            *g=Some(Live{phone:req.viewer,session_id:req.session_id.clone(),stop:tx});
        }
        eprintln!("remote desktop: session {} for phone {} ({}) until {}",short(&req.session_id),&crate::trust::to_hex(&req.viewer)[..16],req.perm.as_str(),expires_at);
        // Control: permission prompts stay on the PC until this helper has exited (approvals::forwarding).
        let control=req.perm==Level::Control;
        if control{crate::approvals::REMOTE_CONTROL_SESSIONS.fetch_add(1,std::sync::atomic::Ordering::SeqCst);}
        let me=self.clone();let (phone,perm,session)=(req.viewer,req.perm,req.session_id.clone());
        tokio::spawn(async move{
            let reason=watch(&rt,&mut child,&mut lines,rx,phone,perm).await;
            let _=stdin.write_all(b"{\"stop\":{}}\n").await;drop(stdin);
            if tokio::time::timeout(Duration::from_secs(2),child.wait()).await.is_err(){let _=child.kill().await;}
            if let Ok(mut g)=me.live.lock(){if g.as_ref().is_some_and(|l|l.session_id==session){*g=None;}}
            // The helper has exited (or was killed): it can no longer inject anything.
            if control{crate::approvals::REMOTE_CONTROL_SESSIONS.fetch_sub(1,std::sync::atomic::Ordering::SeqCst);}
            eprintln!("remote desktop: session {} ended ({reason})",short(&session));
        });
        Ok(body)
    }

    /// Keeps one warm helper while Remote Desktop is on and no session runs; replaces it when it
    /// ended, got old, or its TURN credential nears expiry. Call often; it returns at once when busy.
    pub async fn keep_warm(&self,client:&reqwest::Client,relay:&reqwest::Url,token:&str,now:i64){
        if self.active(){return;}
        let Ok(mut g)=self.warm.try_lock()else{return};
        if let Some(w)=g.as_mut(){
            let ok=w.child.try_wait().ok().flatten().is_none()&&w.born.elapsed()<WARM_MAX&&w.turn_exp-now>15*60_000;
            if ok{return;}
            if let Some(w)=g.take(){retire(w).await;}
        }
        let turn=self.turn(client,relay,token,now).await;
        let turn_exp=self.turn.lock().ok().and_then(|t|t.as_ref().map(|(_,e)|*e)).unwrap_or(now+WARM_MAX.as_millis() as i64+15*60_000);
        let Ok((child,mut stdin,mut lines))=spawn_helper()else{return};
        if stdin.write_all(format!("{}
",json!({"prepare":{"turn":turn}})).as_bytes()).await.is_err(){return;}
        let ready=tokio::time::timeout(Duration::from_secs(6),async{
            loop{let l=lines.next_line().await.ok()??;if l.contains("\"ready\""){return Some(());}}
        }).await.ok().flatten();
        if ready.is_some(){*g=Some(Warm{child,stdin,lines,born:std::time::Instant::now(),turn_exp});}
        else{eprintln!("remote desktop: warm helper did not get ready");}
    }
    /// Remote Desktop switched off: let the warm helper go (it deletes its TURN allocation).
    pub async fn drop_warm(&self){
        let Ok(mut g)=self.warm.try_lock()else{return};
        if let Some(w)=g.take(){retire(w).await;}
    }
    /// Keeps a TURN credential ready while Remote Desktop is on, so opening a session does not wait
    /// for one (round trip to the relay). Cheap when one is cached.
    pub async fn keep_turn_ready(&self,client:&reqwest::Client,relay:&reqwest::Url,token:&str,now:i64){
        let fresh=self.turn.lock().ok().and_then(|g|g.as_ref().map(|(_,exp)|exp-now>15*60_000)).unwrap_or(false);
        if fresh||now-self.turn_tried.load(std::sync::atomic::Ordering::Relaxed)<5*60_000{return;}
        let _=self.turn(client,relay,token,now).await;
    }
    /// A TURN credential for this PC, reused until 15 minutes before it expires. None without TURN.
    async fn turn(&self,client:&reqwest::Client,relay:&reqwest::Url,token:&str,now:i64)->Option<Value>{
        if let Some((v,exp))=self.turn.lock().ok()?.clone(){if exp-now>15*60_000{return Some(v);}}
        self.turn_tried.store(now,std::sync::atomic::Ordering::Relaxed);
        let mut url=relay.clone();url.set_path("/v1/devices/turn");
        let r=client.post(url).bearer_auth(token).timeout(Duration::from_secs(5)).send().await.ok()?;
        if !r.status().is_success(){return None;}
        let v:Value=r.json().await.ok()?;
        let urls=v.get("urls")?.as_array()?.iter().filter_map(Value::as_str).filter(|u|u.len()<=256).take(4).map(|u|json!(u)).collect::<Vec<_>>();
        let (user,pass,exp)=(v.get("username")?.as_str()?,v.get("password")?.as_str()?,v.get("expiresAt")?.as_i64()?);
        if urls.is_empty()||user.len()>128||pass.len()>128{return None;}
        let c=json!({"urls":urls,"username":user,"password":pass});
        *self.turn.lock().ok()?=Some((c.clone(),exp));
        Some(c)
    }
}

/// Closes the helper's stdin so it frees its TURN allocation and exits; killed only if it hangs.
async fn retire(w:Warm){
    let Warm{mut child,stdin,..}=w;
    drop(stdin);
    if tokio::time::timeout(Duration::from_secs(2),child.wait()).await.is_err(){let _=child.kill().await;}
}

/// Starts the pinned helper next to the agent (hash checked on a held file, clean environment, job object).
fn spawn_helper()->Result<(tokio::process::Child,tokio::process::ChildStdin,Lines),&'static str>{
        let path=desk::helper_path().ok_or("failed")?;
        let (hold,digest)=desk::hold_helper(&path).map_err(|_|"failed")?;
        if !desk::helper_trusted(&digest){eprintln!("remote desktop: the helper next to the agent is not the one this agent was built with");return Err("failed");}
        let dev=desk::HELPER_SHA256.is_none();
        if dev{eprintln!("remote desktop: development build, helper not pinned (sha256 {})",crate::trust::to_hex(&digest));}
        let mut cmd=tokio::process::Command::new(&path);
        cmd.arg("--agent-ipc").env_clear();
        for k in ["SystemRoot","windir","TEMP","TMP"]{if let Some(v)=std::env::var_os(k){cmd.env(k,v);}}
        // The spike's measurement knobs (DESK_*), development builds only.
        if dev{for (k,v) in std::env::vars_os(){if k.to_string_lossy().starts_with("DESK_"){cmd.env(k,v);}}}
        cmd.stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::inherit()).kill_on_drop(true);
        let mut child=cmd.spawn().map_err(|_|"failed")?;
        drop(hold);
        crate::control::bind_to_agent(&child);
        let (Some(stdin),Some(stdout))=(child.stdin.take(),child.stdout.take())else{return Err("failed")};
        Ok((child,stdin,BufReader::new(stdout).lines()))
}

/// Runs until the session must end; returns why.
async fn watch(rt:&Runtime,child:&mut tokio::process::Child,lines:&mut tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,mut stop:tokio::sync::watch::Receiver<bool>,phone:[u8;32],perm:Level)->&'static str{
    // Monotonic deadline (round 9, item 8).
    let deadline=tokio::time::Instant::now()+Duration::from_millis(desk::SESSION_MS as u64);
    let mut check=tokio::time::interval(Duration::from_secs(2));
    loop{
        tokio::select!{
            _=stop.changed()=>return "closed",
            _=tokio::time::sleep_until(deadline)=>return "expired",
            _=child.wait()=>return "helper ended",
            line=lines.next_line()=>match line{
                Ok(Some(l))=>{
                    if let Ok(v)=serde_json::from_str::<Value>(&l){
                        if let Some(s)=v.get("state").and_then(Value::as_str){
                            eprintln!("remote desktop: {s}{}",v.get("path").and_then(Value::as_str).map(|p|format!(" via {p}")).unwrap_or_default());
                            if s=="closed"{return "disconnected";}
                        }
                    }else if !l.trim().is_empty(){
                        // The helper's own progress lines (input counters, display, PC state): kept
                        // for a foreground run (`pygg-sync-agent` in a terminal); bounded length.
                        eprintln!("desk helper: {}",l.chars().take(300).collect::<String>());
                    }
                }
                _=>return "helper ended",
            },
            // Switch off, grant revoked or phone removed: end at once.
            _=check.tick()=>if rt.desk_allows(&phone,perm).is_err(){return "permission withdrawn";},
        }
    }
}
