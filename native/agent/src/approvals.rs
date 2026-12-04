//! Remote approvals: permission prompts waiting for an answer from the paired phone.
//!
//! The hook long-polls `POST /v1/approvals`; the agent answers at once (no decision) unless the
//! user switched "Away" on from the phone and the relay is reachable. Pending prompts travel in
//! the heartbeat; decisions come back in the heartbeat reply. Everything is bounded: at most
//! `MAX_PENDING` prompts, each for at most `TTL_MS`, after which Claude Code shows its own dialog.
use serde::{Deserialize,Serialize};
use std::{collections::HashMap,sync::{Arc,Mutex}};
use tokio::sync::oneshot;

pub const TTL_MS:i64=300_000;
pub const MAX_PENDING:usize=8;
/// A heartbeat counts as "relay reachable" for this long after it was accepted.
pub const REACHABLE_MS:i64=60_000;
/// Keyboard or mouse input on this PC within this window means someone is at the PC.
pub const PRESENT_MS:u64=60_000;

/// Milliseconds since the last keyboard/mouse input in this Windows session, when known.
#[cfg(windows)]
pub fn idle_ms()->Option<u64>{
    use windows_sys::Win32::{UI::Input::KeyboardAndMouse::{GetLastInputInfo,LASTINPUTINFO},System::SystemInformation::GetTickCount};
    let mut info=LASTINPUTINFO{cbSize:std::mem::size_of::<LASTINPUTINFO>() as u32,dwTime:0};
    // SAFETY: plain out-parameter struct with its size set, as documented for GetLastInputInfo.
    if unsafe{GetLastInputInfo(&mut info)}==0{return None;}
    Some(u64::from(unsafe{GetTickCount()}.wrapping_sub(info.dwTime)))
}
#[cfg(not(windows))]
pub fn idle_ms()->Option<u64>{None}
/// Someone used this PC recently (unknown counts as not present, so Away still works elsewhere).
pub fn recently_active()->bool{
    // Tests (and headless checks) can opt out of the presence check.
    if std::env::var_os("PYGG_SYNC_IGNORE_PRESENCE").is_some(){return false;}
    idle_ms().is_some_and(|ms|ms<PRESENT_MS)
}

#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Approval{pub approval_id:String,pub session_key:String,pub tool:String,pub summary:String,pub created_at:i64,pub expires_at:i64,
    #[serde(skip_serializing_if="Option::is_none")]
    pub questions:Option<serde_json::Value>,
    /// Which agent asks (claude-code, codex, cursor); the phone shows it on the card.
    #[serde(skip_serializing_if="Option::is_none")]
    pub provider:Option<String>,
    /// Always allow choices this PC offers for this prompt (rules.rs); none for questions.
    #[serde(skip_serializing_if="Vec::is_empty")]
    pub remember:Vec<crate::rules::RememberOption>}

#[derive(Clone,Debug,Deserialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Decision{pub approval_id:String,pub behavior:String,
    #[serde(default)]
    pub answers:Option<serde_json::Value>,
    #[serde(default)]
    pub remember:Option<String>}
/// What the waiting hook receives.
#[derive(Clone,Debug,PartialEq,Eq)]
pub struct Answer{pub behavior:String,pub answers:Option<serde_json::Value>}

#[derive(Clone,Copy,Debug,Serialize,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct AwayReport{pub on:bool,pub changed_at:i64}

struct Pending{approval:Approval,reply:Option<oneshot::Sender<Answer>>,offer:Option<crate::rules::Offer>,forced:bool}

#[derive(Default)]
struct Inner{
    pending:HashMap<String,Pending>,
    /// Last value the relay told us (source of truth for "away").
    away:bool,
    /// A change made on this PC that the relay has not confirmed yet.
    local_change:Option<AwayReport>,
    /// When a heartbeat was last accepted; prompts are only forwarded while the relay is reachable.
    reachable_at:Option<i64>,
}

/// Control helpers still running (desk_session): prompts stay on the PC while any exists, until the
/// helper has really exited, also when a new session replaces it (Codex round 12, item 1).
pub static REMOTE_CONTROL_SESSIONS:std::sync::atomic::AtomicU32=std::sync::atomic::AtomicU32::new(0);

#[derive(Clone,Default)]
pub struct Approvals{inner:Arc<Mutex<Inner>>,rules:Arc<Mutex<crate::rules::Rules>>}

/// Removes the pending entry when the hook request ends for any reason (answer, timeout,
/// hook killed by Claude Code because the user answered on the PC).
pub struct Ticket{approvals:Approvals,id:String}
impl Ticket{pub fn id(&self)->String{self.id.clone()}}
impl Drop for Ticket{
    fn drop(&mut self){if let Ok(mut g)=self.approvals.inner.lock(){g.pending.remove(&self.id);}}
}

impl Approvals{
    /// Always allow rules (rules.rs); without this only session rules exist.
    pub fn with_rules(self,rules:crate::rules::Rules)->Self{if let Ok(mut r)=self.rules.lock(){*r=rules;}self}
    /// A rule the phone chose earlier allows this prompt: answer it without asking.
    pub fn auto_allowed(&self,provider:&str,tool:&str,summary:&str,session_key:&str,workdir:Option<&std::path::Path>)->bool{
        self.rules.lock().is_ok_and(|mut r|r.allows(provider,tool,summary,session_key,workdir))
    }
    /// Offer Always allow for a pending prompt (not for questions).
    pub fn set_offer(&self,id:&str,offer:crate::rules::Offer){
        let persistent=self.rules.lock().is_ok_and(|r|r.persistent());
        let Ok(mut g)=self.inner.lock()else{return};
        let Some(p)=g.pending.get_mut(id)else{return};
        if p.approval.questions.is_some(){return}
        let offer=crate::rules::Offer{project:offer.project.clone().filter(|_|persistent),..offer};
        p.approval.remember=offer.options();p.offer=Some(offer);
    }
    /// Whether a new prompt should be forwarded to the phone right now. Never during a remote
    /// desktop control session: the person controlling sees the PC's own prompt, and injected input
    /// cannot yet be told apart from someone at the PC (docs/remote-desktop/14, round 11 item 3).
    pub fn forwarding(&self,now:i64)->bool{
        if REMOTE_CONTROL_SESSIONS.load(std::sync::atomic::Ordering::Relaxed)>0{return false;}
        self.inner.lock().is_ok_and(|g|g.away&&g.local_change.is_none_or(|c|c.on)&&g.reachable_at.is_some_and(|t|now-t<REACHABLE_MS))
    }
    pub fn away(&self)->bool{self.inner.lock().is_ok_and(|g|g.local_change.map_or(g.away,|c|c.on))}
    /// Register a prompt; None when forwarding is off or the table is full.
    pub fn request(&self,session_key:String,tool:String,summary:String,now:i64)->Option<(Ticket,oneshot::Receiver<Answer>)>{self.request_with(session_key,tool,summary,None,now)}
    pub fn request_with(&self,session_key:String,tool:String,summary:String,questions:Option<serde_json::Value>,now:i64)->Option<(Ticket,oneshot::Receiver<Answer>)>{
        if !self.forwarding(now){return None;}
        self.insert(session_key,tool,summary,questions,now,false)
    }
    /// Sessions started from the phone have no dialog on the PC: always ask the phone.
    pub fn request_forced(&self,session_key:String,tool:String,summary:String,questions:Option<serde_json::Value>,now:i64)->Option<(Ticket,oneshot::Receiver<Answer>)>{
        self.insert(session_key,tool,summary,questions,now,true)
    }
    /// Session keys that have a prompt waiting for the phone.
    pub fn waiting_keys(&self)->std::collections::HashSet<String>{
        self.inner.lock().map(|g|g.pending.values().map(|p|p.approval.session_key.clone()).collect()).unwrap_or_default()
    }
    fn insert(&self,session_key:String,tool:String,summary:String,questions:Option<serde_json::Value>,now:i64,forced:bool)->Option<(Ticket,oneshot::Receiver<Answer>)>{
        let mut g=self.inner.lock().ok()?;
        g.pending.retain(|_,p|p.approval.expires_at>now);
        if g.pending.len()>=MAX_PENDING{return None;}
        let id=uuid::Uuid::new_v4().to_string();
        let (tx,rx)=oneshot::channel();
        g.pending.insert(id.clone(),Pending{approval:Approval{approval_id:id.clone(),session_key,tool,summary,created_at:now,expires_at:now+TTL_MS,questions,provider:None,remember:vec![]},reply:Some(tx),offer:None,forced});
        Some((Ticket{approvals:self.clone(),id},rx))
    }
    pub fn set_provider(&self,id:&str,provider:&str){
        if let Ok(mut g)=self.inner.lock(){if let Some(p)=g.pending.get_mut(id){p.approval.provider=Some(provider.to_string());}}
    }
    /// Prompts to report in the next heartbeat.
    pub fn pending(&self,now:i64)->Vec<Approval>{
        let Ok(g)=self.inner.lock()else{return vec![]};
        let mut v:Vec<Approval>=g.pending.values().map(|p|p.approval.clone()).filter(|a|a.expires_at>now).collect();
        v.sort_by_key(|a|a.created_at);v
    }
    /// A decision signed by a trusted phone (docs/51 step 3): it must name a pending prompt, its
    /// digest must match what this PC sent (so a relay cannot show the phone something else),
    /// and answers must fit the questions. Returns whether it was applied.
    pub fn resolve_signed(&self,approval_id:&str,behavior:&str,answers:Option<serde_json::Value>,digest:&str,remember:Option<String>)->bool{
        let Some(approval)=self.inner.lock().ok().and_then(|g|g.pending.get(approval_id).map(|p|p.approval.clone()))else{return false};
        if crate::signed::approval_digest(&approval)!=digest.to_ascii_lowercase(){return false;}
        if !matches!(behavior,"allow"|"deny"){return false;}
        let answers=if behavior=="allow"{answers}else{None};
        match (&approval.questions,&answers){
            (Some(q),Some(a)) if valid_answers(q,a)=>{},
            (None,None)=>{},
            (Some(_),None) if behavior=="deny"=>{},
            _=>return false,
        }
        self.resolve(&[Decision{approval_id:approval_id.to_string(),behavior:behavior.to_string(),answers,remember}]);true
    }
    /// Away changed by a signed command: this PC applies it and reports it in the heartbeat.
    pub fn set_away_signed(&self,on:bool,now:i64){
        if let Ok(mut g)=self.inner.lock(){g.away=on;g.local_change=Some(AwayReport{on,changed_at:now});if !on{release(&mut g);}}
    }
    /// Heartbeat accepted while signatures are required: the relay's Away value only confirms
    /// a change this PC reported; it never turns Away on or off by itself.
    pub fn relay_reply_signed(&self,away:Option<bool>,now:i64){
        let Ok(mut g)=self.inner.lock()else{return};
        g.reachable_at=Some(now);
        if g.local_change.is_some_and(|c|Some(c.on)==away){g.local_change=None;}
    }
    pub fn has_pending(&self)->bool{self.inner.lock().is_ok_and(|g|!g.pending.is_empty())}
    /// Deliver relay decisions to waiting hooks. Unknown ids and bad values are ignored.
    pub fn resolve(&self,decisions:&[Decision]){
        let Ok(mut g)=self.inner.lock()else{return};
        for d in decisions{
            if !matches!(d.behavior.as_str(),"allow"|"deny"){continue;}
            let Some(p)=g.pending.get_mut(&d.approval_id)else{continue};
            if p.reply.is_none(){continue;}
            // Questions need answers; anything else must not carry any.
            let answers=if d.behavior=="allow"{d.answers.clone()}else{None};
            if d.behavior=="allow"&&p.approval.questions.is_some()!=answers.is_some(){continue;}
            // Always allow: only a scope this PC offered for this very prompt.
            if d.behavior=="allow"{
                if let (Some(scope),Some(offer))=(&d.remember,&p.offer){
                    if p.approval.remember.iter().any(|o|&o.scope==scope){if let Ok(mut r)=self.rules.lock(){r.add(offer,scope,p.approval.created_at);}}
                }
            }
            if let Some(tx)=p.reply.take(){let _=tx.send(Answer{behavior:d.behavior.clone(),answers});}
        }
    }
    /// The session moved on (tool ran, turn ended): the prompt was answered on the PC.
    pub fn cancel_session(&self,session_key:&str){
        if let Ok(mut g)=self.inner.lock(){g.pending.retain(|_,p|p.approval.session_key!=session_key);}
    }
    /// Heartbeat accepted; `away` is the relay's current value.
    pub fn relay_reply(&self,away:Option<bool>,now:i64){
        let Ok(mut g)=self.inner.lock()else{return};
        g.reachable_at=Some(now);
        if let Some(on)=away{
            g.away=on;
            if g.local_change.is_some_and(|c|c.on==on){g.local_change=None;}
            if !on{release(&mut g);}
        }
    }
    /// Relay unreachable or disconnected: stop forwarding new prompts.
    pub fn relay_lost(&self){if let Ok(mut g)=self.inner.lock(){g.reachable_at=None;release(&mut g);}}
    /// A change on this PC (desktop app, or the user typed a prompt here).
    pub fn set_local(&self,on:bool,now:i64){
        if let Ok(mut g)=self.inner.lock(){
            if g.away!=on||g.local_change.is_some(){g.local_change=Some(AwayReport{on,changed_at:now});}
            if !on{release(&mut g);}
        }
    }
    /// Unconfirmed local change to report in the heartbeat.
    pub fn report(&self)->Option<AwayReport>{self.inner.lock().ok()?.local_change}
}

/// Hands prompts that only went to the phone because the user was away back to the PC: dropping
/// the sender ends the hook's wait at once (it then shows the agent's own dialog).
fn release(g:&mut Inner){for p in g.pending.values_mut(){if !p.forced{p.reply=None;}}}

#[cfg(test)]
mod tests{
    use super::*;
    #[test]
    fn back_at_the_pc_releases_away_prompts_not_phone_runs(){
        let a=Approvals::default();a.relay_reply(Some(true),0);
        let (_t1,mut away)=a.request_with("s1".into(),"Bash".into(),"ls".into(),None,0).unwrap();
        let (_t2,mut phone)=a.request_forced("s2".into(),"Bash".into(),"ls".into(),None,0).unwrap();
        a.set_local(false,1);
        assert!(matches!(away.try_recv(),Err(tokio::sync::oneshot::error::TryRecvError::Closed)),"away prompt released");
        assert!(matches!(phone.try_recv(),Err(tokio::sync::oneshot::error::TryRecvError::Empty)),"phone run keeps waiting");
    }
    #[test]
    fn second_answer_in_a_batch_is_ignored(){
        let a=Approvals::default();a.relay_reply(Some(true),0);
        let (_t,rx)=a.request_with("s".into(),"Bash".into(),"ls".into(),None,0).unwrap();
        let id=a.pending(0)[0].approval_id.clone();
        a.resolve(&[Decision{approval_id:id.clone(),behavior:"deny".into(),answers:None,remember:None},Decision{approval_id:id,behavior:"allow".into(),answers:None,remember:None}]);
        assert_eq!(rx.blocking_recv().unwrap().behavior,"deny");
    }
    #[test]
    fn forwards_only_when_away_and_reachable(){
        let a=Approvals::default();let now=1_000_000;
        assert!(a.request("k".into(),"Bash".into(),"ls".into(),now).is_none(),"not away");
        a.relay_reply(Some(true),now);
        let (ticket,mut rx)=a.request("k".into(),"Bash".into(),"ls".into(),now).unwrap();
        assert_eq!(a.pending(now).len(),1);
        a.resolve(&[Decision{approval_id:"other".into(),behavior:"allow".into(),answers:None,remember:None},Decision{approval_id:a.pending(now)[0].approval_id.clone(),behavior:"deny".into(),answers:None,remember:None}]);
        assert_eq!(rx.try_recv().unwrap().behavior,"deny");
        drop(ticket);assert!(a.pending(now).is_empty(),"ticket drop clears the entry");
        assert!(a.request("k".into(),"Bash".into(),"".into(),now+REACHABLE_MS).is_none(),"relay silent for a minute");
    }
    #[test]
    fn local_prompt_turns_away_off_until_relay_confirms(){
        let a=Approvals::default();let now=5;
        a.relay_reply(Some(true),now);assert!(a.away());
        a.set_local(false,now);assert!(!a.away());assert!(!a.forwarding(now));
        assert_eq!(a.report(),Some(AwayReport{on:false,changed_at:now}));
        a.relay_reply(Some(true),now+1);assert!(a.report().is_some(),"stale relay value does not undo the local change");
        a.relay_reply(Some(false),now+2);assert!(a.report().is_none());assert!(!a.away());
    }
    #[test]
    fn bounded_and_cancelled_by_session_progress(){
        let a=Approvals::default();a.relay_reply(Some(true),0);
        let tickets:Vec<_>=(0..MAX_PENDING).map(|i|a.request(format!("s{i}"),"Bash".into(),"".into(),0).unwrap()).collect();
        assert!(a.request("x".into(),"Bash".into(),"".into(),0).is_none());
        a.cancel_session("s0");assert_eq!(a.pending(0).len(),MAX_PENDING-1);
        assert!(a.pending(TTL_MS).is_empty(),"expired prompts are not reported");
        drop(tickets);
    }
}

/// Desktop app helpers: read the away state from the running agent, or turn it off ("I'm back").
pub async fn local_away(port:u16,token:&str)->anyhow::Result<serde_json::Value>{
    let client=reqwest::Client::builder().no_proxy().timeout(std::time::Duration::from_secs(2)).build()?;
    let r=client.get(format!("http://127.0.0.1:{port}/v1/away")).bearer_auth(token).send().await?;
    anyhow::ensure!(r.status().is_success(),"agent unavailable");
    Ok(r.json().await?)
}
pub async fn local_back(port:u16,token:&str)->anyhow::Result<()>{
    let client=reqwest::Client::builder().no_proxy().timeout(std::time::Duration::from_secs(2)).build()?;
    let r=client.put(format!("http://127.0.0.1:{port}/v1/away")).bearer_auth(token).json(&serde_json::json!({"on":false})).send().await?;
    anyhow::ensure!(r.status().is_success(),"agent unavailable");Ok(())
}

/// Answers name every question and only its labels (multi-select joined with ", "), as in
/// packages/protocol validAnswers.
pub fn valid_answers(questions:&serde_json::Value,answers:&serde_json::Value)->bool{
    let (Some(qs),Some(a))=(questions.as_array(),answers.as_object())else{return false};
    if a.len()!=qs.len(){return false;}
    qs.iter().all(|q|{
        let Some(text)=q.get("question").and_then(|v|v.as_str())else{return false};
        let Some(given)=a.get(text).and_then(|v|v.as_str())else{return false};
        let labels:std::collections::HashSet<&str>=q.get("options").and_then(|o|o.as_array()).into_iter().flatten().filter_map(|o|o.get("label")?.as_str()).collect();
        let picked:Vec<&str>=given.split(", ").collect();
        let multi=q.get("multiSelect").and_then(|v|v.as_bool())==Some(true);
        let unique:std::collections::HashSet<&&str>=picked.iter().collect();
        (multi||picked.len()==1)&&unique.len()==picked.len()&&picked.iter().all(|l|labels.contains(l))
    })
}
