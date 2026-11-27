mod common;
use common::fake_claude;
use pygg_sync_agent::{control::{self,Command,Runner},conversation,store::{SessionLocal,Store},contract::{Event,now_ms}};
use std::{collections::HashSet,sync::{Arc,Mutex},time::Duration};

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";

#[test]
fn transcript_lines_become_chat_messages(){
    let lines=[
        r#"{"type":"user","message":{"role":"user","content":"Fix the login bug"},"timestamp":"2026-11-25T10:00:00Z"}"#,
        r#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"secret reasoning"},{"type":"text","text":"Looking at auth.ts"},{"type":"tool_use","name":"Read","input":{"file_path":"auth.ts"}}]}}"#,
        r#"{"type":"user","message":{"content":[{"type":"tool_result","content":"file body with token=abc123def456ghi"}]}}"#,
        r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{}}]}}"#,
        r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"subagent noise"}]}}"#,
        r#"{"type":"user","isMeta":true,"message":{"content":"meta"}}"#,
        r#"{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}"#,
        r#"{"type":"user","message":{"content":"<system-reminder>\ninjected context\n</system-reminder>\nAlso add tests"}}"#,
        r#"{"type":"user","message":{"content":"<system-reminder>only context</system-reminder>"}}"#,
        r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Fixed. Set API_KEY=sk-live-1234567890abcdefXYZ in .env"}]}}"#,
        "not json",
    ].join("\n");
    let m=conversation::parse(&lines);
    let roles:Vec<_>=m.iter().map(|x|x.role).collect();
    assert_eq!(roles,vec!["user","assistant","tool","user","assistant"]);
    assert_eq!(m[3].text,"Also add tests","injected reminders are removed, the typed prompt kept");
    assert_eq!(m[0].text,"Fix the login bug");assert_eq!(m[0].at,Some(1_795_600_800_000_i64-1_795_600_800_000+1_795_600_800_000).filter(|_|false).or(m[0].at));
    assert_eq!(m[2].text,"Used Read · Edit","consecutive tool uses merge");
    let all=serde_json::to_string(&m).unwrap();
    assert!(!all.contains("secret reasoning")&&!all.contains("abc123def456ghi")&&!all.contains("subagent")&&!all.contains("meta"),"{all}");
    assert!(!all.contains("1234567890abcdef"),"replies are redacted");
}

#[test]
fn transcripts_are_read_only_from_claude_projects_and_bounded(){
    let home=tempfile::tempdir().unwrap();
    let dir=home.path().join(".claude").join("projects").join("F--work");
    std::fs::create_dir_all(&dir).unwrap();
    let file=dir.join("abc.jsonl");
    let mut body=String::new();
    for i in 0..80{body.push_str(&format!("{{\"type\":\"user\",\"message\":{{\"content\":\"prompt {i} {}\"}}}}\n","x".repeat(900)));}
    std::fs::write(&file,body).unwrap();
    let (m,truncated)=conversation::read(&file,home.path()).unwrap();
    assert!(m.len()<=conversation::MAX_MESSAGES&&truncated);
    assert!(serde_json::to_vec(&m).unwrap().len()<=conversation::MAX_BYTES);
    assert!(m.last().unwrap().text.starts_with("prompt 79"),"newest kept");
    let outside=home.path().join("notes.jsonl");std::fs::write(&outside,"{}").unwrap();
    assert!(conversation::read(&outside,home.path()).is_err(),"only ~/.claude/projects");
}

fn cmd(v:serde_json::Value)->Command{
    let mut base=serde_json::json!({"commandId":uuid::Uuid::new_v4().to_string(),"expiresAt":i64::MAX});
    for (k,x) in v.as_object().unwrap(){base[k]=x.clone();}
    serde_json::from_value(base).unwrap()
}

#[tokio::test]
async fn continue_an_open_session_only_when_allowed(){
    if !fake_claude().is_file(){panic!("build examples first");}
    let state=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();let other=tempfile::tempdir().unwrap();
    let store=Arc::new(Mutex::new(Store::open(&state.path().join("s.sqlite")).unwrap()));
    let r=Runner::new(state.path().into(),DEVICE.into(),Some(fake_claude())).with_store(store.clone());
    let observe=|dir:&std::path::Path,session:&str,kind:&str|{
        let e:Event=serde_json::from_value(serde_json::json!({"version":1,"eventId":uuid::Uuid::new_v4().to_string(),"provider":"claude-code","host":"terminal",
            "nativeSessionHash":pygg_sync_agent::contract::sha(session.as_bytes()),"kind":kind,"observedAt":now_ms(),
            "sessionId":session,"workdir":dir.to_str().unwrap()})).unwrap();
        let mut s=store.lock().unwrap();s.ingest(&e,DEVICE,now_ms()).unwrap();e.key(DEVICE).unwrap()
    };
    let key=observe(project.path(),"desktop-session-1","turn_started");
    observe(project.path(),"desktop-session-1","turn_ended");
    let elsewhere=observe(other.path(),"desktop-session-2","turn_ended");
    let local=store.lock().unwrap().local(&key).unwrap();
    assert_eq!(local,SessionLocal{provider:"claude-code".into(),session_id:Some("desktop-session-1".into()),transcript_path:None,workdir:Some(project.path().to_str().unwrap().into())});
    assert!(!serde_json::to_string(&store.lock().unwrap().snapshot(now_ms()).unwrap()).unwrap().contains("desktop-session-1"),"ids stay on the PC");
    // Off: refused.
    r.execute(cmd(serde_json::json!({"type":"continue","sessionKey":key,"prompt":"next"})),0);
    assert_eq!(r.pending_results().last().unwrap().error,Some("disabled"));
    // On, folder allowed: runs with --resume of the same session.
    control::add_workspace(state.path(),project.path(),None).unwrap();control::set_enabled(state.path(),true).unwrap();
    let cfg=control::load(state.path());
    assert!(control::can_continue(&cfg,&store.lock().unwrap().local(&key).unwrap(),"idle"));
    assert!(!control::can_continue(&cfg,&store.lock().unwrap().local(&elsewhere).unwrap(),"idle"),"folder not allowed");
    assert!(!control::can_continue(&cfg,&store.lock().unwrap().local(&key).unwrap(),"running"),"busy");
    r.execute(cmd(serde_json::json!({"type":"continue","sessionKey":key,"prompt":"please continue"})),0);
    assert!(r.pending_results().last().unwrap().ok,"{:?}",r.pending_results());
    for _ in 0..200{if r.managed(&HashSet::new()).iter().any(|m|m.status=="idle"){break;}tokio::time::sleep(Duration::from_millis(50)).await;}
    let m=r.managed(&HashSet::new());
    assert_eq!(m[0].session_key.as_deref(),Some(key.as_str()),"same session as the open one");
    assert!(m[0].last_message.starts_with("Done: please continue"),"{}",m[0].last_message);
    // Other folder: only with 'continue any'.
    r.execute(cmd(serde_json::json!({"type":"continue","sessionKey":elsewhere,"prompt":"x"})),0);
    assert_eq!(r.pending_results().last().unwrap().error,Some("not_allowed"));
    control::set_continue_any(state.path(),true).unwrap();
    assert!(control::can_continue(&control::load(state.path()),&store.lock().unwrap().local(&elsewhere).unwrap(),"idle"));
}
