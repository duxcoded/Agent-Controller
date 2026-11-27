use pygg_sync_agent::{approvals::{Approvals,Decision},collector::{self,Collector},contract::now_ms,store::Store};
use serde_json::{json,Value};
use std::{sync::{Arc,Mutex},time::{Duration,Instant}};

const TOKEN:&str="0123456789abcdef0123456789abcdef0123456789abcdef";

async fn serve(approvals:Approvals)->(String,Arc<Mutex<Store>>,tempfile::TempDir){
    // SAFETY: set before any server task reads it; every test sets the same value.
    unsafe{std::env::set_var("PYGG_SYNC_IGNORE_PRESENCE","1");}
    let dir=tempfile::tempdir().unwrap();
    let store=Arc::new(Mutex::new(Store::open(&dir.path().join("s.sqlite")).unwrap()));
    let state=Collector{store:store.clone(),device:"5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f".into(),token:TOKEN.into(),
        changed:Arc::new(tokio::sync::Notify::new()),health:Default::default(),quota:Arc::new(Mutex::new(Default::default())),approvals,runner:None,projects:None};
    let listener=tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base=format!("http://{}",listener.local_addr().unwrap());
    tokio::spawn(async move{axum::serve(listener,collector::router(state)).await.unwrap();});
    (base,store,dir)
}
fn request()->Value{
    json!({"event":{"version":1,"eventId":uuid::Uuid::new_v4().to_string(),"provider":"claude-code","host":"terminal","nativeSessionHash":"c".repeat(64),
        "kind":"approval_requested","observedAt":now_ms(),"project":"PyggSync"},"tool":"Bash","summary":"npm test"})
}
async fn ask(base:&str,body:&Value)->reqwest::Response{
    reqwest::Client::new().post(format!("{base}/v1/approvals")).bearer_auth(TOKEN).json(body).send().await.unwrap()
}

#[tokio::test]
async fn not_away_answers_immediately_without_a_decision(){
    let (base,_store,_dir)=serve(Approvals::default()).await;
    let start=Instant::now();
    let r=ask(&base,&request()).await;
    assert_eq!(r.status(),204);
    assert!(start.elapsed()<Duration::from_millis(500),"no delay at the PC");
    let r=reqwest::Client::new().post(format!("{base}/v1/approvals")).json(&request()).send().await.unwrap();
    assert_eq!(r.status(),401);
}

#[tokio::test]
async fn away_waits_for_the_phone_and_returns_its_decision(){
    let approvals=Approvals::default();
    approvals.relay_reply(Some(true),now_ms());
    let (base,store,_dir)=serve(approvals.clone()).await;
    let pending=tokio::spawn({let base=base.clone();async move{ask(&base,&request()).await}});
    // The prompt shows up for the next heartbeat and the session turns waiting_approval.
    let id=loop{
        if let Some(a)=approvals.pending(now_ms()).first(){break a.approval_id.clone();}
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    assert_eq!(approvals.pending(now_ms())[0].summary,"npm test");
    let status=store.lock().unwrap().snapshot(now_ms()).unwrap()[0].status.clone();
    assert_eq!(status,"waiting_approval");
    approvals.resolve(&[Decision{approval_id:id,behavior:"allow".into(),answers:None,remember:None}]);
    let r=pending.await.unwrap();
    assert_eq!(r.status(),200);
    assert_eq!(r.json::<Value>().await.unwrap(),json!({"behavior":"allow"}));
    assert!(approvals.pending(now_ms()).is_empty(),"answered prompts leave the heartbeat");
}

#[tokio::test]
async fn session_moving_on_releases_the_wait_but_keeps_away(){
    let approvals=Approvals::default();
    approvals.relay_reply(Some(true),now_ms());
    let (base,_store,_dir)=serve(approvals.clone()).await;
    let pending=tokio::spawn({let base=base.clone();async move{ask(&base,&request()).await}});
    while approvals.pending(now_ms()).is_empty(){tokio::time::sleep(Duration::from_millis(20)).await;}
    // The prompt was answered on the PC and the session started a new turn.
    let prompt=json!({"version":1,"eventId":uuid::Uuid::new_v4().to_string(),"provider":"claude-code","host":"terminal","nativeSessionHash":"c".repeat(64),"kind":"turn_started","observedAt":now_ms()});
    let r=reqwest::Client::new().post(format!("{base}/v1/observe")).bearer_auth(TOKEN).json(&prompt).send().await.unwrap();
    assert!(r.status().is_success());
    assert_eq!(pending.await.unwrap().status(),204,"no decision: Claude Code keeps its own dialog");
    // Prompts from other Claude sessions on this PC do not mean the user is back: Away stays on.
    assert!(approvals.away());
    assert_eq!(approvals.report(),None);
    let away:Value=reqwest::Client::new().put(format!("{base}/v1/away")).bearer_auth(TOKEN).json(&json!({"on":false})).send().await.unwrap().json().await.unwrap();
    assert_eq!(away["away"],false,"\"I'm back\" in the desktop app turns it off");
    assert!(!approvals.away());
}

#[tokio::test]
async fn question_answers_reach_the_hook(){
    let approvals=Approvals::default();
    approvals.relay_reply(Some(true),now_ms());
    let (base,_store,_dir)=serve(approvals.clone()).await;
    let mut body=request();
    body["tool"]=json!("AskUserQuestion");body["summary"]=json!("");
    body["questions"]=json!([{"question":"Which framework?","header":"","multiSelect":false,"options":[{"label":"React","description":""}]}]);
    let pending=tokio::spawn({let base=base.clone();async move{ask(&base,&body).await}});
    let id=loop{if let Some(a)=approvals.pending(now_ms()).first(){break a.approval_id.clone();}tokio::time::sleep(Duration::from_millis(20)).await;};
    assert!(approvals.pending(now_ms())[0].questions.is_some(),"questions travel in the heartbeat");
    // Allow without answers is ignored for a question; the right one is delivered.
    approvals.resolve(&[Decision{approval_id:id.clone(),behavior:"allow".into(),answers:None,remember:None}]);
    approvals.resolve(&[Decision{approval_id:id,behavior:"allow".into(),answers:Some(json!({"Which framework?":"React"})),remember:None}]);
    let r=pending.await.unwrap();
    assert_eq!(r.json::<Value>().await.unwrap(),json!({"behavior":"allow","answers":{"Which framework?":"React"}}));
}
