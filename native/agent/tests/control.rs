mod common;
use common::fake_claude;
use pygg_sync_agent::control::{self,Command,Line,Runner,parse_line,phone_text};
use std::{collections::HashSet,time::Duration};

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";

fn cmd(kind:&str,workspace:Option<&str>,managed:Option<&str>,prompt:Option<&str>)->Command{
    serde_json::from_value(serde_json::json!({"commandId":uuid::Uuid::new_v4().to_string(),"type":kind,"workspaceId":workspace,"managedId":managed,"prompt":prompt,"expiresAt":i64::MAX})).unwrap()
}
async fn until(runner:&Runner,f:impl Fn(&control::Managed)->bool)->control::Managed{
    for _ in 0..200{
        if let Some(m)=runner.managed(&HashSet::new()).into_iter().find(|m|f(m)){return m;}
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("timed out: {:?}",runner.managed(&HashSet::new()));
}

#[test]
fn stream_json_lines(){
    assert_eq!(parse_line(r#"{"type":"system","subtype":"init","session_id":"abc"}"#),Line::Init("abc".into()));
    assert_eq!(parse_line(r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"mcp__github__create_issue"}]}}"#),Line::Tool("mcp:github".into()));
    assert_eq!(parse_line(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#),Line::Text("hi".into()));
    assert_eq!(parse_line(r#"{"type":"result","subtype":"success","is_error":false,"result":"ok"}"#),Line::Result{text:"ok".into(),error:false});
    assert_eq!(parse_line("not json"),Line::Other);
    let long="x".repeat(5000);
    let t=phone_text(&format!("line one\napi_key=abc123def456ghi\n{long}"));
    assert!(t.encode_utf16().count()<=control::MAX_LAST_MESSAGE&&t.ends_with('…'));
    assert!(!t.contains("abc123def456ghi")&&t.contains("line one\n"));
}

#[test]
fn config_lives_on_this_pc(){
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    assert!(!control::load(dir.path()).enabled,"off by default");
    let w=control::add_workspace(dir.path(),project.path(),Some("Site\n")).unwrap();
    assert!(w.id.starts_with("ws-")&&w.name=="Site");
    assert_eq!(control::add_workspace(dir.path(),project.path(),None).unwrap().id,w.id,"same folder once");
    assert!(control::add_workspace(dir.path(),&project.path().join("missing"),None).is_err());
    assert!(control::set_enabled(dir.path(),true).unwrap().enabled);
    assert!(control::remove_workspace(dir.path(),&w.id).unwrap());
    assert!(control::load(dir.path()).workspaces.is_empty());
}

#[tokio::test]
async fn refuses_when_off_unknown_expired_or_repeated(){
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let runner=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude()));
    let w=control::add_workspace(dir.path(),project.path(),None).unwrap();
    let off=cmd("start",Some(&w.id),None,Some("hi"));
    assert!(runner.execute(off.clone(),0));
    control::set_enabled(dir.path(),true).unwrap();
    assert!(!runner.execute(off,0),"each command id runs at most once");
    runner.execute(cmd("start",Some("ws-unknown"),None,Some("hi")),0);
    let mut expired=cmd("start",Some(&w.id),None,Some("hi"));expired.expires_at=10;
    runner.execute(expired,11);
    runner.execute(cmd("prompt",None,Some("11111111-1111-4111-8111-111111111111"),Some("hi")),0);
    let errors:Vec<_>=runner.pending_results().iter().map(|r|r.error).collect();
    assert_eq!(errors,vec![Some("disabled"),Some("unknown_workspace"),Some("expired"),Some("unknown_session")]);
    assert!(runner.managed(&HashSet::new()).is_empty());
}

#[tokio::test]
async fn start_continue_and_stop_a_managed_session(){
    if !fake_claude().is_file(){panic!("build examples first: {}",fake_claude().display());}
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let store=std::sync::Arc::new(std::sync::Mutex::new(pygg_sync_agent::store::Store::open(&dir.path().join("s.sqlite")).unwrap()));
    let runner=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude())).with_store(store.clone());
    let w=control::add_workspace(dir.path(),project.path(),None).unwrap();
    control::set_enabled(dir.path(),true).unwrap();
    runner.execute(cmd("start",Some(&w.id),None,Some("create x")),0);
    let r=runner.pending_results();assert!(r[0].ok);let id=r[0].managed_id.clone().unwrap();
    let m=until(&runner,|m|m.status=="idle").await;
    assert_eq!(m.managed_id,id);
    assert_eq!(m.session_key.as_deref(),Some(control::session_key(DEVICE,"fake-session-1").as_str()));
    assert!(m.last_message.starts_with("Done: create x"),"{}",m.last_message);
    assert!(!m.last_message.contains("abc123def456"),"reply is redacted");
    // Finished: prompts the user answers at the PC in this session are no longer forced to the phone.
    assert!(!runner.is_managed(&pygg_sync_agent::contract::sha(b"fake-session-1")));
    // The end of the turn is recorded for the monitored session list (idle, not waiting).
    let row=store.lock().unwrap().snapshot(pygg_sync_agent::contract::now_ms()).unwrap();
    assert_eq!(row[0].session_key,m.session_key.clone().unwrap());
    assert_eq!(row[0].status,"idle");
    // Claude has exited, so after an agent restart (a new store generation) it is still listed as ended.
    let after=pygg_sync_agent::store::Store::open(&dir.path().join("s.sqlite")).unwrap().snapshot(pygg_sync_agent::contract::now_ms()).unwrap();
    assert_eq!((after[0].status.as_str(),after[0].freshness),("idle","observed"));
    runner.ack_results(&runner.pending_results());
    // Continue the same session, then stop a long turn.
    runner.execute(cmd("prompt",None,Some(&id),Some("sleep please")),0);
    until(&runner,|m|m.status=="running"&&m.last_message.contains("sleep please")).await;
    runner.execute(cmd("prompt",None,Some(&id),Some("again")),0);
    assert_eq!(runner.pending_results().last().unwrap().error,Some("busy"),"one turn at a time");
    runner.execute(cmd("stop",None,Some(&id),None),0);
    let m=until(&runner,|m|m.status=="interrupted").await;
    assert_eq!(m.last_message,"Stopped from the phone.");
    // A failing turn is reported as failed.
    runner.execute(cmd("prompt",None,Some(&id),Some("fail now")),0);
    until(&runner,|m|m.status=="failed").await;
    // Removing the folder from the allowlist blocks further prompts.
    control::remove_workspace(dir.path(),&w.id).unwrap();
    runner.execute(cmd("prompt",None,Some(&id),Some("more")),0);
    assert_eq!(runner.pending_results().last().unwrap().error,Some("unknown_workspace"));
}

#[test]
fn environment_api_key_only_when_claude_code_would_use_it(){
    let key="sk-ant-api03-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxABCDEFGHIJKLMNOPQRST";
    let logged_in=serde_json::json!({"oauthAccount":{"emailAddress":"x"},"customApiKeyResponses":{"approved":[],"rejected":[]}});
    assert!(!control::key_policy(key,&logged_in),"subscription login wins over an unapproved key");
    let approved=serde_json::json!({"oauthAccount":{"emailAddress":"x"},"customApiKeyResponses":{"approved":["ABCDEFGHIJKLMNOPQRST"]}});
    assert!(control::key_policy(key,&approved),"key the user approved in Claude Code is kept");
    assert!(control::key_policy(key,&serde_json::json!({})),"no login: the key is the only credential");
}

#[tokio::test]
async fn managed_runs_are_still_listed_after_an_agent_restart(){
    if !fake_claude().is_file(){panic!("build examples first: {}",fake_claude().display());}
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let w=control::add_workspace(dir.path(),project.path(),None).unwrap();
    control::set_enabled(dir.path(),true).unwrap();
    let first=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude()));
    first.execute(cmd("start",Some(&w.id),None,Some("hello")),0);
    let done=until(&first,|m|m.status=="idle").await;
    drop(first);
    // A new agent run lists the same finished run, and the phone can still continue it.
    let second=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude()));
    let again=second.managed(&HashSet::new());
    assert_eq!(again.len(),1);
    assert_eq!((again[0].managed_id.as_str(),again[0].status.as_str(),&again[0].last_message),(done.managed_id.as_str(),"idle",&done.last_message));
    second.execute(cmd("prompt",None,Some(&done.managed_id),Some("more")),0);
    until(&second,|m|m.managed_id==done.managed_id&&m.status=="idle"&&m.updated_at>done.updated_at).await;
    assert!(second.pending_results().iter().all(|r|r.ok));
}

#[test]
fn a_run_cut_off_by_a_restart_is_ended_in_the_session_list(){
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let now=pygg_sync_agent::contract::now_ms();
    let key=control::session_key(DEVICE,"cut-session");
    std::fs::write(dir.path().join("managed.json"),serde_json::to_vec(&serde_json::json!([{"info":{"managedId":"m-1","workspaceId":"ws-1","sessionKey":key,"status":"running","activity":"Bash","lastMessage":"","startedAt":now-60_000,"updatedAt":now-30_000},"claude_session":"cut-session","cwd":project.path()}])).unwrap()).unwrap();
    let store=std::sync::Arc::new(std::sync::Mutex::new(pygg_sync_agent::store::Store::open(&dir.path().join("s.sqlite")).unwrap()));
    let runner=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude())).with_store(store.clone());
    let m=runner.managed(&HashSet::new());
    assert_eq!((m[0].status.as_str(),m[0].last_message.as_str()),("interrupted","Stopped: the agent on the PC restarted."));
    let rows=store.lock().unwrap().snapshot(now+1_000).unwrap();
    assert_eq!((rows[0].session_key.as_str(),rows[0].status.as_str(),rows[0].freshness),(key.as_str(),"interrupted","observed"));
    // Saved as interrupted: the next start does not record it again.
    assert!(std::fs::read_to_string(dir.path().join("managed.json")).unwrap().contains("\"interrupted\""));
}

#[test]
fn the_heartbeat_never_lists_more_runs_than_the_relay_accepts(){
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let now=pygg_sync_agent::contract::now_ms();
    let runs:Vec<_>=(0..6).map(|i|serde_json::json!({"info":{"managedId":format!("00000000-0000-4000-8000-00000000000{i}"),"workspaceId":"ws-1","sessionKey":null,"status":"idle","activity":null,"lastMessage":"","startedAt":now-60_000+i,"updatedAt":now-30_000+i},"claude_session":null,"cwd":project.path()})).collect();
    std::fs::write(dir.path().join("managed.json"),serde_json::to_vec(&runs).unwrap()).unwrap();
    let runner=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude()));
    assert!(runner.managed(&HashSet::new()).len()<=control::MAX_MANAGED);
}

#[test]
fn codex_json_lines(){
    use pygg_sync_agent::control::parse_codex_line;
    assert_eq!(parse_codex_line(r#"{"type":"thread.started","thread_id":"01a2-thread"}"#),Line::Init("01a2-thread".into()));
    assert_eq!(parse_codex_line(r#"{"type":"item.completed","item":{"id":"i0","type":"agent_message","text":"hi"}}"#),Line::Text("hi".into()));
    assert_eq!(parse_codex_line(r#"{"type":"item.started","item":{"type":"command_execution","command":"npm test"}}"#),Line::Tool("Bash".into()));
    assert_eq!(parse_codex_line(r#"{"type":"item.completed","item":{"type":"file_change"}}"#),Line::Tool("Edit".into()));
    assert_eq!(parse_codex_line(r#"{"type":"turn.completed","usage":{}}"#),Line::Result{text:String::new(),error:false});
    assert_eq!(parse_codex_line(r#"{"type":"turn.failed","error":{"message":"boom"}}"#),Line::Result{text:"boom".into(),error:true});
    assert_eq!(parse_codex_line(r#"{"type":"error","message":"You've hit your usage limit"}"#),Line::RateLimit);
    assert_eq!(parse_codex_line("not json"),Line::Other);
}

#[test]
fn managed_runs_name_their_agent_only_when_not_claude(){
    let m=|agent:&str|serde_json::to_value(control::Managed{managed_id:"m".into(),workspace_id:"ws-1".into(),session_key:None,status:"idle".into(),activity:None,last_message:String::new(),started_at:1,updated_at:1,agent:agent.into()}).unwrap();
    assert!(m("claude-code").get("agent").is_none(),"older relays and phones see the same shape");
    assert_eq!(m("codex")["agent"],"codex");
    assert_ne!(control::session_key_for("d","codex","s"),control::session_key_for("d","claude-code","s"));
    assert_eq!(control::session_key("d","s"),control::session_key_for("d","claude-code","s"));
}

#[test]
fn an_allowed_folder_matches_however_the_session_spells_it(){
    // Folders are stored resolved; a session may report the same folder unresolved (a symlink such
    // as macOS /var -> /private/var, a Windows short name, or `..` as here).
    let state=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    std::fs::create_dir(project.path().join("sub")).unwrap();
    control::add_workspace(state.path(),project.path(),None).unwrap();
    let cfg=control::load(state.path());
    let roundabout=project.path().join("sub").join("..");
    assert!(control::allowed_folder(&cfg,&roundabout).is_some());
    assert!(control::allowed_folder(&cfg,&project.path().join("sub")).is_some(),"inside the folder");
    let outside=tempfile::tempdir().unwrap();
    assert!(control::allowed_folder(&cfg,outside.path()).is_none());
    assert!(control::allowed_folder(&cfg,&project.path().join("sub").join("..").join("..")).is_none(),"the parent is not allowed");
}
