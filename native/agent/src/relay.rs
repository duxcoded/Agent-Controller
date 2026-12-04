use anyhow::{Result,ensure};
use serde::Serialize;
use reqwest::{Client,Url};
use std::time::Duration;
use crate::{contract::Snapshot,discovery::{Provider,Candidate}};

#[derive(Serialize)]
#[serde(rename_all="camelCase")]
pub struct Heartbeat<'a>{
    pub protocol:u8,pub device_id:&'a str,pub name:&'a str,pub platform:&'a str,
    pub providers:&'a [Provider],pub inventory:&'a [Candidate],pub sessions:&'a [Snapshot],pub collector_enabled:bool,
    /// Codex sample in the original single-provider field (older relays and apps).
    #[serde(skip_serializing_if="Option::is_none")]
    pub quota:Option<&'a crate::quota::Quota>,
    /// One fresh sample per provider (claude-code, codex).
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub quotas:&'a [crate::quota::Quota],
    /// Permission prompts waiting for the phone (remote approvals); omitted when none.
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub approvals:&'a [crate::approvals::Approval],
    /// Only right after a change on this PC that the relay has not confirmed yet.
    #[serde(skip_serializing_if="Option::is_none")]
    pub away:Option<crate::approvals::AwayReport>,
    /// Remote control (FR-03): only sent when switched on in this PC's control.json.
    #[serde(skip_serializing_if="Option::is_none")]
    pub remote_control:Option<bool>,
    /// Remote Desktop switch (docs/remote-desktop/10): only sent while signed commands are required.
    #[serde(skip_serializing_if="Option::is_none")]
    pub remote_desktop:Option<bool>,
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub workspaces:&'a [crate::control::WorkspaceInfo],
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub managed:&'a [crate::control::Managed],
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub command_results:&'a [crate::control::CommandResult],
    /// Projects: folder name, git summary, latest test/build (FR-08). Never the folder path.
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub projects:&'a [crate::projects::ProjectView],
    /// Task queues per allowed folder (M5).
    #[serde(skip_serializing_if="<[_]>::is_empty")]
    pub queues:&'a [crate::queue::QueueView],
    /// This PC only obeys commands signed by a phone paired face to face (docs/51 step 3).
    #[serde(skip_serializing_if="Option::is_none")]
    pub signed:Option<bool>,
    /// With `signed`: short ids of the trusted phones (see signed::Runtime::trusted_ids).
    /// Sent (possibly empty) whenever `signed` is: an empty list means "no phone is trusted".
    #[serde(skip_serializing_if="Option::is_none")]
    pub trusted_phones:Option<&'a [String]>,
    /// docs/51 step 5: the relay logins of the trusted phones; only they see this PC. Sent only
    /// when every trusted phone has one (phones paired before logins were recorded: no filter).
    #[serde(skip_serializing_if="Option::is_none")]
    pub viewers:Option<&'a [String]>,
}
/// Relay -> PC channel carried by the heartbeat reply. Older relays send neither field.
#[derive(Debug,Default,serde::Deserialize)]
pub struct Reply{
    #[serde(default)]
    pub decisions:Vec<crate::approvals::Decision>,
    #[serde(default)]
    pub away:Option<AwayState>,
}
#[derive(Debug,serde::Deserialize)]
pub struct AwayState{pub on:bool}
pub fn endpoint(base:&str)->Result<Url>{
    let mut url=Url::parse(base)?;
    ensure!(url.scheme()=="http"&&url.host_str()==Some("127.0.0.1")&&url.username().is_empty()&&url.password().is_none()&&url.path()=="/"&&url.query().is_none()&&url.fragment().is_none(),"development relay must be loopback HTTP");
    url.set_path("/v1/devices/heartbeat");Ok(url)
}
pub fn configured_endpoint()->Result<Url>{
    let mode=std::env::var("PYGG_SYNC_MODE").unwrap_or_else(|_|"development".into());
    match mode.as_str(){
        "development"=>endpoint(&std::env::var("PYGG_SYNC_SERVER").unwrap_or_else(|_|"http://127.0.0.1:8787".into())),
        "self-hosted"=>remote_endpoint(&std::env::var("PYGG_SYNC_SERVER")?),
        _=>anyhow::bail!("unknown relay mode"),
    }
}
pub fn remote_endpoint(base:&str)->Result<Url>{
    let mut url=Url::parse(base)?;
    ensure!(url.scheme()=="https"&&url.host_str().is_some()&&url.username().is_empty()&&url.password().is_none()&&url.path()=="/"&&url.query().is_none()&&url.fragment().is_none(),"self-hosted relay requires a trusted HTTPS origin");
    url.set_path("/v1/devices/heartbeat");Ok(url)
}
pub fn configured_token()->Result<String>{
    if std::env::var("PYGG_SYNC_MODE").as_deref()==Ok("self-hosted"){
        let token=crate::local::token("PYGG_SYNC_DEVICE_TOKEN")?;
        ensure!(token.len()==64&&token.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)),"invalid device credential");
        Ok(token)
    }else{crate::local::token("PYGG_SYNC_DEV_TOKEN")}
}
/// Where heartbeats go. `Off` = local-only monitoring (no relay configured yet).
#[derive(Clone,PartialEq,Eq)]
pub enum Target{Off,On{url:Url,token:String}}
/// True when the launching environment explicitly configures a relay (development/CI/legacy setups).
pub fn env_configured()->bool{
    ["PYGG_SYNC_MODE","PYGG_SYNC_DEV_TOKEN","PYGG_SYNC_DEVICE_TOKEN"].iter().any(|k|std::env::var_os(k).is_some())
}
/// Explicit environment wins; otherwise the connection saved in the OS vault; otherwise local-only.
pub fn resolve()->Result<Target>{
    if env_configured(){return Ok(Target::On{url:configured_endpoint()?,token:configured_token()?});}
    match pygg_sync_vault::connection(){
        Ok(Some(c))=>Ok(Target::On{url:remote_endpoint(&c.origin)?,token:c.token}),
        _=>Ok(Target::Off),
    }
}
/// Collector secret: explicit environment, else the OS vault (created on first use).
pub fn collector_secret()->Result<String>{
    if std::env::var_os("PYGG_SYNC_COLLECTOR_TOKEN").is_some(){return crate::local::token("PYGG_SYNC_COLLECTOR_TOKEN");}
    pygg_sync_vault::ensure_collector()
}
pub fn client()->Result<Client>{
    Ok(Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(5)).build()?)
}
pub async fn attempt(client:&Client,url:&Url,token:&str,payload:&impl serde::Serialize)->crate::health::Outcome{exchange(client,url,token,payload).await.0}
/// Send a heartbeat and read the bounded reply (decisions for pending approvals, away switch).
pub async fn exchange(client:&Client,url:&Url,token:&str,payload:&impl serde::Serialize)->(crate::health::Outcome,Reply){
    use crate::health::Outcome;
    let Ok(mut response)=client.post(url.clone()).bearer_auth(token).json(payload).send().await else{return (Outcome::Unavailable,Reply::default())};
    let outcome=match response.status().as_u16(){
        200..=299=>Outcome::Accepted,
        401|403=>Outcome::Unauthorized,
        429=>Outcome::RateLimited,
        400..=499=>Outcome::Rejected,
        _=>Outcome::Unavailable,
    };
    if outcome!=Outcome::Accepted{return (outcome,Reply::default());}
    let mut body=Vec::new();
    while let Ok(Some(chunk))=response.chunk().await{
        if body.len()+chunk.len()>16384{return (outcome,Reply::default());}
        body.extend_from_slice(&chunk);
    }
    (outcome,serde_json::from_slice(&body).unwrap_or_default())
}
pub async fn send(client:&Client,url:&Url,token:&str,payload:&Heartbeat<'_>)->Result<()>{
    ensure!(attempt(client,url,token,payload).await==crate::health::Outcome::Accepted,"heartbeat rejected or unavailable");Ok(())
}
