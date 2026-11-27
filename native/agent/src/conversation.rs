//! Conversations: read Claude Code's own transcript (JSONL) for the phone's chat view, on request.
//!
//! Privacy (decided with the user): only when the phone opens a session, the last 30 messages
//! (prompts, Claude's text replies, one compact line per tool use) leave the PC, redacted line by
//! line, ≤48 KB, kept 10 minutes by the relay. Thinking, tool inputs/outputs, meta and subagent
//! entries are never included. Only files under ~/.claude/projects (Claude Code) and
//! ~/.codex/sessions (Codex rollouts) are read.
use anyhow::{Context,Result,ensure};
use serde::Serialize;
use serde_json::Value;
use std::{io::{Read,Seek,SeekFrom},path::Path};

pub const MAX_MESSAGES:usize=30;
pub const MAX_BYTES:usize=48*1024;
const MAX_TEXT:usize=4000;
const TAIL:u64=10*1024*1024;

#[derive(Clone,Debug,Serialize,PartialEq,Eq)]
pub struct Message{pub role:&'static str,pub text:String,pub at:Option<i64>}

/// "Share conversations" (last reply + chat on request). On by default.
pub fn sharing(dir:&Path)->bool{
    std::fs::read(dir.join("usage.json")).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).and_then(|v|v["shareConversations"].as_bool()).unwrap_or(true)
}
pub fn set_sharing(dir:&Path,on:bool)->Result<()>{
    let path=dir.join("usage.json");
    let mut v=std::fs::read(&path).ok().and_then(|b|serde_json::from_slice::<Value>(&b).ok()).filter(Value::is_object).unwrap_or(serde_json::json!({}));
    v["shareConversations"]=serde_json::json!(on);
    std::fs::write(path,serde_json::to_vec(&v)?)?;Ok(())
}
fn clip(text:&str)->String{
    let red:Vec<String>=text.lines().map(pygg_sync_hook::redact).collect();
    let joined=red.join("\n");
    let mut out=String::new();
    for c in joined.chars(){
        let c=if c.is_control()&&c!='\n'&&c!='\t'{' '}else{c};
        if out.len()+c.len_utf8()>MAX_TEXT{out.push('…');break;}
        out.push(c);
    }
    out.trim().to_string()
}
fn at(v:&Value)->Option<i64>{
    chrono::DateTime::parse_from_rfc3339(v["timestamp"].as_str()?).ok().map(|d|d.timestamp_millis())
}
fn strip_reminders(text:&str)->String{
    const OPEN:&str="<system-reminder>";const CLOSE:&str="</system-reminder>";
    let mut out=String::new();let mut rest=text;
    while let Some(i)=rest.find(OPEN){
        out.push_str(&rest[..i]);
        match rest[i..].find(CLOSE){Some(j)=>rest=&rest[i+j+CLOSE.len()..],None=>{rest="";}}
    }
    out.push_str(rest);
    out.trim().to_string()
}
/// Messages from transcript lines, oldest first.
pub fn parse(lines:&str)->Vec<Message>{
    let mut out=vec![];
    for line in lines.lines(){
        let Ok(v)=serde_json::from_str::<Value>(line)else{continue};
        if v["isSidechain"]==true||v["isMeta"]==true{continue;}
        let content=&v["message"]["content"];
        match v["type"].as_str(){
            Some("user")=>{
                let text=match content{
                    Value::String(s)=>s.clone(),
                    Value::Array(a)=>a.iter().filter(|c|c["type"]=="text").filter_map(|c|c["text"].as_str()).collect::<Vec<_>>().join("\n"),
                    _=>String::new(),
                };
                // Context the app injects (<system-reminder> blocks) is not what the user typed.
                let text=strip_reminders(&text);
                // Slash-command and hook wrappers are not what the user typed.
                if text.trim().is_empty()||text.starts_with("<command-")||text.starts_with("<local-command")||text.starts_with("<system-reminder>"){continue;}
                out.push(Message{role:"user",text:clip(&text),at:at(&v)});
            }
            Some("assistant")=>{
                let Some(parts)=content.as_array()else{continue};
                let text=parts.iter().filter(|c|c["type"]=="text").filter_map(|c|c["text"].as_str()).collect::<Vec<_>>().join("\n");
                if !text.trim().is_empty(){out.push(Message{role:"assistant",text:clip(&text),at:at(&v)});}
                let tools:Vec<String>=parts.iter().filter(|c|c["type"]=="tool_use").filter_map(|c|c["name"].as_str()).filter_map(pygg_sync_hook::tool_name).collect();
                if !tools.is_empty(){
                    // Merge consecutive tool lines: "Used Bash · Edit".
                    if let Some(last)=out.last_mut().filter(|m|m.role=="tool"&&m.text.len()<200){for t in tools{last.text.push_str(" · ");last.text.push_str(&t);}}
                    else{out.push(Message{role:"tool",text:format!("Used {}",tools.join(" · ")),at:at(&v)});}
                }
            }
            _=>{}
        }
    }
    out
}
/// Codex rollout (`~/.codex/sessions/…/rollout-*.jsonl`): `response_item` lines carry the
/// messages and tool calls. Instructions and environment blocks Codex injects are skipped.
pub fn parse_codex(lines:&str)->Vec<Message>{
    let mut out:Vec<Message>=vec![];
    for line in lines.lines(){
        let Ok(v)=serde_json::from_str::<Value>(line)else{continue};
        if v["type"]!="response_item"{continue;}
        let p=&v["payload"];
        let at=v["timestamp"].as_str().and_then(|t|chrono::DateTime::parse_from_rfc3339(t).ok()).map(|d|d.timestamp_millis());
        match p["type"].as_str(){
            Some("message")=>{
                let role=match p["role"].as_str(){Some("user")=>"user",Some("assistant")=>"assistant",_=>continue};
                let text=p["content"].as_array().into_iter().flatten().filter(|c|matches!(c["type"].as_str(),Some("input_text"|"output_text"))).filter_map(|c|c["text"].as_str()).collect::<Vec<_>>().join("\n");
                let t=text.trim_start();
                if t.is_empty()||t.starts_with("<environment_context>")||t.starts_with("<user_instructions>")||t.starts_with("<permissions")||t.starts_with("# AGENTS.md")||t.starts_with("<turn_aborted>"){continue;}
                out.push(Message{role,text:clip(&text),at});
            }
            Some("function_call"|"custom_tool_call"|"local_shell_call")=>{
                let name=match p["name"].as_str(){Some("exec"|"shell"|"exec_command")|None=>"Bash".to_string(),Some("apply_patch")=>"Edit".to_string(),Some(n)=>pygg_sync_hook::tool_name(n).unwrap_or_else(||n.to_string())};
                if let Some(last)=out.last_mut().filter(|m|m.role=="tool"&&m.text.len()<200){if !last.text.ends_with(&name){last.text.push_str(" · ");last.text.push_str(&name);}}
                else{out.push(Message{role:"tool",text:format!("Used {name}"),at});}
            }
            _=>{}
        }
    }
    out
}
/// Last messages of a session's transcript, bounded. Reads only Claude Code transcripts under
/// ~/.claude/projects and Codex rollouts under ~/.codex/sessions.
pub fn read(transcript:&Path,home:&Path)->Result<(Vec<Message>,bool)>{
    let file=std::fs::canonicalize(transcript).context("transcript not found")?;
    let under=|dir:&Path|std::fs::canonicalize(dir).ok().is_some_and(|r|file.starts_with(r));
    let codex=under(&home.join(".codex").join("sessions"));
    ensure!((codex||under(&home.join(".claude").join("projects")))&&file.extension().is_some_and(|e|e=="jsonl"),"not an agent transcript");
    let mut f=std::fs::File::open(&file)?;
    let len=f.metadata()?.len();
    let start=len.saturating_sub(TAIL);
    f.seek(SeekFrom::Start(start))?;
    let mut bytes=Vec::new();
    f.take(TAIL).read_to_end(&mut bytes)?;
    let buf=String::from_utf8_lossy(&bytes).into_owned();
    // Skip a partial first line when we started mid-file.
    let body=if start>0{buf.split_once('\n').map(|(_,r)|r).unwrap_or("")}else{&buf};
    let mut msgs=if codex{parse_codex(body)}else{parse(body)};
    let mut truncated=msgs.len()>MAX_MESSAGES||start>0;
    if msgs.len()>MAX_MESSAGES{msgs.drain(..msgs.len()-MAX_MESSAGES);}
    while serde_json::to_vec(&msgs).map(|b|b.len()).unwrap_or(0)>MAX_BYTES&&!msgs.is_empty(){msgs.remove(0);truncated=true;}
    Ok((msgs,truncated))
}
/// Upload a requested chat to the relay (`POST /v1/devices/transcripts`).
pub fn body(command_id:&str,messages:&[Message],truncated:bool)->serde_json::Value{serde_json::json!({"commandId":command_id,"messages":messages,"truncated":truncated})}
/// `body` as is, or sealed to the phone that asked (envelope::seal_reply).
pub async fn upload(client:&reqwest::Client,heartbeat:&reqwest::Url,token:&str,body:&serde_json::Value)->Result<()>{
    let mut url=heartbeat.clone();url.set_path("/v1/devices/transcripts");
    let r=client.post(url).bearer_auth(token).json(body).send().await?;
    ensure!(r.status().is_success(),"relay refused the transcript");Ok(())
}

#[cfg(test)]
mod codex_tests{
    use super::*;
    #[test]
    fn codex_rollout_keeps_user_assistant_and_tools(){
        let body=[
            r#"{"timestamp":"2026-11-27T10:10:40.000Z","type":"session_meta","payload":{"id":"t1"}}"#,
            r#"{"timestamp":"2026-11-27T10:10:41.000Z","type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"<permissions instructions>"}]}}"#,
            r#"{"timestamp":"2026-11-27T10:10:41.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>cwd</environment_context>"}]}}"#,
            r#"{"timestamp":"2026-11-27T10:10:42.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"create hello.txt"}]}}"#,
            r#"{"timestamp":"2026-11-27T10:10:43.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"echo"}}"#,
            r#"{"timestamp":"2026-11-27T10:10:44.000Z","type":"response_item","payload":{"type":"function_call","name":"apply_patch","arguments":"{}"}}"#,
            r#"{"timestamp":"2026-11-27T10:10:45.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done."}]}}"#,
            r#"{"timestamp":"2026-11-27T10:10:45.000Z","type":"event_msg","payload":{"type":"task_complete"}}"#,
        ].join("\n");
        let m=parse_codex(&body);
        let got:Vec<(&str,&str)>=m.iter().map(|m|(m.role,m.text.as_str())).collect();
        assert_eq!(got,vec![("user","create hello.txt"),("tool","Used Bash · Edit"),("assistant","Done.")]);
        assert!(m[0].at.is_some());
    }
}
