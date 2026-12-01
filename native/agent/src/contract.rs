use anyhow::{ensure,Result};
use serde::{Deserialize,Serialize};
use sha2::{Digest,Sha256};
use std::time::{SystemTime,UNIX_EPOCH};
use uuid::Uuid;

pub const TTL:i64=120_000;
pub const MAX_SESSIONS:i64=1000;
pub const MAX_RECEIPTS:i64=10_000;

pub fn now_ms()->i64{
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d|d.as_millis().min(i64::MAX as u128) as i64).unwrap_or(0)
}
pub fn sha(value:&[u8])->String{format!("{:x}",Sha256::digest(value))}
pub fn canonical_uuid(value:&str)->bool{
    Uuid::parse_str(value).is_ok_and(|id|id.to_string()==value)
}
fn hash_id(value:&str)->bool{value.len()==64&&value.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b))}
#[derive(Clone,Debug,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Event{
    pub version:u8,
    pub event_id:String,
    pub provider:String,
    pub host:String,
    pub native_session_hash:String,
    pub kind:String,
    pub observed_at:i64,
    #[serde(skip_serializing_if="Option::is_none")]
    pub native_turn_hash:Option<String>,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub project:Option<String>,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub activity:Option<String>,
    /// Full working directory: kept on this PC (projects.rs), never sent to the relay.
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub workdir:Option<String>,
    /// Test/build summary of a command the AI agent ran (tool events only).
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub check:Option<crate::projects::Check>,
    /// Claude Code session id and transcript path: kept on this PC (continue, chat on request).
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub session_id:Option<String>,
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub transcript_path:Option<String>,
    /// Start of Claude's last reply (turn_ended only), ≤300 UTF-16 units, redacted by the hook.
    #[serde(default,skip_serializing_if="Option::is_none")]
    pub last_reply:Option<String>,
}
/// Display metadata limits shared with the relay protocol: a folder name and a tool name, never paths or content.
pub fn valid_project(v:&str)->bool{!v.trim().is_empty()&&v.encode_utf16().count()<=64&&!v.chars().any(|c|c.is_control()||c=='/'||c=='\\')}
pub fn valid_activity(v:&str)->bool{!v.is_empty()&&v.len()<=64&&v.bytes().all(|b|b.is_ascii_alphanumeric()||matches!(b,b'_'|b'-'|b'.'|b':'))}
impl Event{
    pub fn parse(bytes:&[u8],now:i64)->Result<Self>{
        ensure!(bytes.len()<=4096,"body_too_large");
        let raw:serde_json::Value=serde_json::from_slice(bytes)?;
        ensure!(raw.get("nativeTurnHash").is_none_or(|v|v.is_string()),"invalid_turn");
        let e:Self=serde_json::from_value(raw)?;
        e.validate(now)?;
        Ok(e)
    }
    pub fn validate(&self,now:i64)->Result<()>{
        ensure!(self.version==1&&canonical_uuid(&self.event_id)&&hash_id(&self.native_session_hash),"invalid_event");
        ensure!(pygg_sync_hook::supported(&self.provider,&self.host),"unsupported_connector");
        ensure!(matches!(self.kind.as_str(),"session_discovered"|"turn_started"|"tool_activity"|"turn_ended"|"failed"|"interrupted"|"rate_limited"|"source_disconnected"|"approval_requested"|"input_requested"),"invalid_kind");
        ensure!(self.project.as_deref().is_none_or(valid_project)&&self.activity.as_deref().is_none_or(valid_activity),"invalid_metadata");
        ensure!(self.activity.is_none()||self.kind=="tool_activity","invalid_metadata");
        ensure!(self.workdir.as_deref().is_none_or(crate::projects::valid_workdir),"invalid_metadata");
        ensure!(self.check.as_ref().is_none_or(|c|c.valid()&&self.kind=="tool_activity"),"invalid_metadata");
        let local_ok=|v:&Option<String>|v.as_deref().is_none_or(|s|!s.is_empty()&&s.len()<=1024&&!s.chars().any(char::is_control));
        ensure!(local_ok(&self.session_id)&&local_ok(&self.transcript_path),"invalid_metadata");
        ensure!(self.transcript_path.as_deref().is_none_or(|p|std::path::Path::new(p).is_absolute()),"invalid_metadata");
        ensure!(self.last_reply.as_deref().is_none_or(|r|self.kind=="turn_ended"&&r.encode_utf16().count()<=300&&!r.chars().any(char::is_control)),"invalid_metadata");
        ensure!(self.native_turn_hash.as_deref().is_none_or(hash_id)&&(self.provider!="windsurf"||self.native_turn_hash.is_some()),"invalid_turn");
        ensure!(self.observed_at>=0&&self.observed_at<=now.saturating_add(30_000)&&now.saturating_sub(self.observed_at)<TTL,"invalid_timestamp");
        Ok(())
    }
    pub fn key(&self,device:&str)->Result<String>{
        // Same JSON tuple as the reference runtime; no native identifier leaves the host.
        Ok(sha(&serde_json::to_vec(&[device,"local",&self.provider,&self.host,&self.native_session_hash])?))
    }
}
#[derive(Clone,Debug,Serialize)]
#[serde(rename_all="camelCase")]
pub struct Snapshot{
    pub session_key:String,pub seq:i64,pub status:String,pub last_known_status:String,
    pub freshness:&'static str,pub last_observed_at:i64,pub source:&'static str,
    pub pending_count:u8,pub provider:String,pub host:String,
    #[serde(skip_serializing_if="Option::is_none")]
    pub project:Option<String>,
    #[serde(skip_serializing_if="Option::is_none")]
    pub activity:Option<String>,
    /// Start of Claude's last reply (shared when "Share conversations" is on).
    #[serde(skip_serializing_if="Option::is_none")]
    pub last_reply:Option<String>,
    /// The phone may send the next prompt to this session (set by the agent loop).
    #[serde(skip_serializing_if="std::ops::Not::not")]
    pub can_continue:bool,
    /// Closed in the middle of a turn (the agent crashed, was killed or quit on an error). Local
    /// only: such a session is listed only when the phone can continue it (main.rs).
    #[serde(skip)]
    pub cut_off:bool,
}
