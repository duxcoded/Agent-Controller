mod common;
use common::fake_claude;
use pygg_sync_agent::{control::{self,Command,Runner},queue::{self,Queue}};
use std::{collections::HashSet,sync::{Arc,Mutex},time::Duration};

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
fn cmd(kind:&str,v:serde_json::Value)->Command{
    let mut base=serde_json::json!({"commandId":uuid::Uuid::new_v4().to_string(),"type":kind,"expiresAt":i64::MAX});
    for (k,x) in v.as_object().unwrap(){base[k]=x.clone();}
    serde_json::from_value(base).unwrap()
}
fn states(r:&Runner)->Vec<(String,String)>{
    r.queues(0).iter().flat_map(|q|q.tasks.iter().map(|t|(t.preview.clone(),t.state.clone()))).collect()
}
async fn settle(r:&Runner,done:impl Fn(&Runner)->bool){
    for _ in 0..300{r.tick(pygg_sync_agent::contract::now_ms());if done(r){return;}tokio::time::sleep(Duration::from_millis(50)).await;}
    panic!("timed out: {:?}",r.queues(0));
}

#[test]
fn queue_store_rules(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("q.sqlite");
    let mut q=Queue::open(&path,1).unwrap();
    for (i,p) in ["a","b","c"].iter().enumerate(){q.enqueue("ws-1",&format!("t{i}"),p,10).unwrap();}
    q.move_to("t2",0,11).unwrap();
    q.cancel("t1",12).unwrap();
    assert_eq!(q.cancel("t1",12),Err("unknown_task"),"only waiting tasks");
    assert_eq!(q.take_next("ws-1",13).unwrap().unwrap().prompt,"c","moved to the front");
    assert!(q.take_next("ws-1",13).unwrap().is_none(),"one at a time");
    drop(q);
    // Agent restart while a task runs: interrupted, queue paused, never re-run automatically.
    let mut q=Queue::open(&path,20).unwrap();
    let v=q.views(20).unwrap();
    assert!(v[0].paused&&v[0].reason.as_deref()==Some("agent_restarted"));
    assert!(v[0].tasks.iter().any(|t|t.task_id=="t2"&&t.state=="interrupted"));
    assert!(q.take_next("ws-1",21).unwrap().is_none());
    q.resume("ws-1").unwrap();
    assert_eq!(q.take_next("ws-1",22).unwrap().unwrap().task_id,"t0");
    // Limits and previews.
    for i in 0..queue::MAX_WAITING{q.enqueue("ws-2",&format!("x{i}"),"token=abc123def456ghi run",30).unwrap();}
    assert_eq!(q.enqueue("ws-2","x-over","p",30),Err("limit"));
    let preview=&q.views(30).unwrap().into_iter().find(|v|v.workspace_id=="ws-2").unwrap().tasks[0].preview;
    assert!(!preview.contains("abc123def456ghi"),"previews are redacted");
    assert_eq!(queue::reset_from_text("Claude AI usage limit reached|1900000000"),Some(1_900_000_000_000));
    assert!(queue::is_rate_limited("You've hit your usage limit"));
}

#[tokio::test]
async fn tasks_run_in_order_in_one_session_and_failures_pause(){
    if !fake_claude().is_file(){panic!("build examples first: {}",fake_claude().display());}
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let q=Arc::new(Mutex::new(Queue::open(&dir.path().join("q.sqlite"),0).unwrap()));
    let r=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude())).with_queue(q.clone());
    let w=control::add_workspace(dir.path(),project.path(),None).unwrap();
    control::set_enabled(dir.path(),true).unwrap();
    for p in ["first","second","fail here","after"]{r.execute(cmd("enqueue",serde_json::json!({"workspaceId":w.id,"prompt":p})),0);}
    assert!(r.pending_results().iter().all(|x|x.ok));
    settle(&r,|r|states(r).iter().any(|(p,s)|p=="fail here"&&s=="failed")).await;
    let s=states(&r);
    assert!(s.contains(&("first".into(),"done".into()))&&s.contains(&("second".into(),"done".into())),"{s:?}");
    assert!(s.contains(&("after".into(),"queued".into())),"a failure pauses the queue: {s:?}");
    assert_eq!(r.queues(0)[0].reason.as_deref(),Some("failed"));
    // One continuing session for the folder.
    let managed=r.managed(&HashSet::new());
    assert_eq!(managed.len(),1);
    assert!(managed[0].session_key.is_some());
    // Resume runs the rest.
    r.execute(cmd("resume",serde_json::json!({"workspaceId":w.id})),0);
    settle(&r,|r|states(r).iter().any(|(p,s)|p=="after"&&s=="done")).await;
}

#[tokio::test]
async fn rate_limit_requeues_and_waits_for_the_reset(){
    if !fake_claude().is_file(){panic!("build examples first");}
    let dir=tempfile::tempdir().unwrap();let project=tempfile::tempdir().unwrap();
    let q=Arc::new(Mutex::new(Queue::open(&dir.path().join("q.sqlite"),0).unwrap()));
    let r=Runner::new(dir.path().into(),DEVICE.into(),Some(fake_claude())).with_queue(q.clone());
    let w=control::add_workspace(dir.path(),project.path(),None).unwrap();
    control::set_enabled(dir.path(),true).unwrap();
    r.execute(cmd("enqueue",serde_json::json!({"workspaceId":w.id,"prompt":"hit the limit"})),0);
    settle(&r,|r|r.queues(0).first().is_some_and(|v|v.reason.as_deref()==Some("rate_limited"))).await;
    let v=&r.queues(0)[0];
    assert_eq!(v.resume_at,Some(1_900_000_000_000),"reset time from Claude's message");
    assert_eq!(v.tasks[0].state,"queued","the task goes back to the queue");
    // Before the reset nothing runs; after it the queue resumes on its own.
    assert!(q.lock().unwrap().take_next(&w.id,1_899_999_999_000).unwrap().is_none());
    assert!(q.lock().unwrap().take_next(&w.id,1_900_000_000_001).unwrap().is_some());
}
