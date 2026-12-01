use pygg_sync_agent::{contract::Event,store::Store};
use uuid::Uuid;

fn event(kind:&str,at:i64,project:Option<&str>,activity:Option<&str>)->Event{
    Event{version:1,event_id:Uuid::new_v4().to_string(),provider:"claude-code".into(),host:"terminal".into(),
        native_session_hash:"a".repeat(64),kind:kind.into(),observed_at:at,native_turn_hash:None,
        project:project.map(Into::into),activity:activity.map(Into::into),workdir:None,check:None,session_id:None,transcript_path:None,last_reply:None}
}

#[test]
fn project_activity_and_waiting_reach_the_snapshot(){
    let dir=tempfile::tempdir().unwrap();
    let mut store=Store::open(&dir.path().join("s.sqlite")).unwrap();
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    store.ingest(&event("turn_started",t,Some("PyggSync"),None),device,t).unwrap();
    store.ingest(&event("tool_activity",t+1,None,Some("Edit")),device,t+1).unwrap();
    let s=&store.snapshot(t+2).unwrap()[0];
    assert_eq!((s.status.as_str(),s.project.as_deref(),s.activity.as_deref()),("running",Some("PyggSync"),Some("Edit")));

    store.ingest(&event("approval_requested",t+3,None,None),device,t+3).unwrap();
    let s=&store.snapshot(t+4).unwrap()[0];
    assert_eq!((s.status.as_str(),s.pending_count),("waiting_approval",1));
    assert_eq!(s.activity.as_deref(),Some("Edit"),"waiting keeps the last tool");

    // A new turn clears the previous tool; idle is a stable observed state for hours.
    store.ingest(&event("turn_started",t+5,None,None),device,t+5).unwrap();
    store.ingest(&event("turn_ended",t+6,None,None),device,t+6).unwrap();
    let s=&store.snapshot(t+6+3_600_000).unwrap()[0];
    assert_eq!((s.status.as_str(),s.freshness,s.activity.as_deref(),s.project.as_deref()),("idle","observed",None,Some("PyggSync")));

    // Running without events for 10 minutes becomes unknown, never completed.
    store.ingest(&event("turn_started",t+7,None,None),device,t+7).unwrap();
    let s=&store.snapshot(t+7+11*60_000).unwrap()[0];
    assert_eq!((s.status.as_str(),s.last_known_status.as_str(),s.freshness),("unknown","running","stale"));
    // Stale for more than 1 h: no longer reported at all.
    assert!(store.snapshot(t+7+61*60_000).unwrap().is_empty());
}

#[test]
fn previous_agent_run_sessions_hidden_after_an_hour(){
    let dir=tempfile::tempdir().unwrap();
    let path=dir.path().join("s.sqlite");
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    Store::open(&path).unwrap().ingest(&event("turn_ended",t,Some("old"),None),device,t).unwrap();
    // Reopen = new agent generation: the old idle session is unknown, shown for 1 h, then hidden.
    let store=Store::open(&path).unwrap();
    assert_eq!(store.snapshot(t+30*60_000).unwrap()[0].status,"unknown");
    assert!(store.snapshot(t+61*60_000).unwrap().is_empty());
}

#[test]
fn unsafe_metadata_is_rejected(){
    let now=1_800_000_000_000;
    for (p,a) in [(Some("a/b"),None),(Some("x\ny"),None),(None,Some("rm -rf")),(Some(""),None)]{
        let kind=if a.is_some(){"tool_activity"}else{"turn_started"};
        assert!(event(kind,now,p,a).validate(now).is_err(),"{p:?} {a:?}");
    }
    assert!(event("turn_started",now,None,Some("Edit")).validate(now).is_err(),"activity only on tool events");
    let v1=br#"{"version":1,"eventId":"6f1c2a9e-0000-4000-8000-1234567890ab","provider":"claude-code","host":"terminal","nativeSessionHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","kind":"turn_started","observedAt":1800000000000}"#;
    assert!(Event::parse(v1,now).is_ok(),"events from older hooks without metadata still parse");
}

#[test]
fn a_finished_session_that_closes_stays_an_hour_with_its_last_state(){
    let dir=tempfile::tempdir().unwrap();
    let mut store=Store::open(&dir.path().join("s.sqlite")).unwrap();
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    store.ingest(&event("turn_started",t,Some("pygg-test"),None),device,t).unwrap();
    store.ingest(&event("turn_ended",t+1,None,None),device,t+1).unwrap();
    // `claude -p` ends with SessionEnd right after its reply.
    store.ingest(&event("source_disconnected",t+2,None,None),device,t+2).unwrap();
    let s=&store.snapshot(t+60_000).unwrap()[0];
    assert_eq!((s.status.as_str(),s.freshness,s.project.as_deref()),("idle","observed",Some("pygg-test")));
    assert!(store.snapshot(t+2+61*60_000).unwrap().is_empty(),"gone after an hour");
}

#[test]
fn ended_sessions_leave_the_snapshot_immediately(){
    let dir=tempfile::tempdir().unwrap();
    let mut store=Store::open(&dir.path().join("s.sqlite")).unwrap();
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    store.ingest(&event("turn_started",t,Some("closed"),None),device,t).unwrap();
    store.ingest(&event("approval_requested",t+1,None,None),device,t+1).unwrap();
    assert_eq!(store.snapshot(t+2).unwrap().len(),1);
    // Closed while it still needed the user (or was running): never "unknown" for an hour. It is
    // interrupted and marked cut off; the agent lists it only when the phone can continue it.
    store.ingest(&event("source_disconnected",t+3,None,None),device,t+3).unwrap();
    let rows=store.snapshot(t+4).unwrap();
    assert_eq!(rows.len(),1);
    assert_eq!((rows[0].status.as_str(),rows[0].cut_off),("interrupted",true));
}

#[test]
fn an_end_for_a_session_never_seen_is_not_stored(){
    let dir=tempfile::tempdir().unwrap();
    let path=dir.path().join("s.sqlite");
    let mut store=Store::open(&path).unwrap();
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    let r=store.ingest(&event("source_disconnected",t,None,None),device,t).unwrap();
    assert_eq!(r.status,"ignored");
    let n:i64=rusqlite::Connection::open(&path).unwrap().query_row("SELECT count(*) FROM native_states",[],|r|r.get(0)).unwrap();
    assert_eq!(n,0);
}

#[test]
fn a_session_that_closed_before_an_agent_restart_stays_listed_as_ended(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("s.sqlite");
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let t=1_800_000_000_000;
    {
        let mut store=Store::open(&path).unwrap();
        store.ingest(&event("turn_started",t,Some("done-before"),None),device,t).unwrap();
        store.ingest(&event("turn_ended",t+1,None,None),device,t+1).unwrap();
        store.ingest(&event("source_disconnected",t+2,None,None),device,t+2).unwrap();
    }
    // A new agent run (new generation): the session closed cleanly, so its end is a fact, not a guess.
    let store=Store::open(&path).unwrap();
    let rows=store.snapshot(t+60_000).unwrap();
    assert_eq!(rows.len(),1);
    assert_eq!((rows[0].status.as_str(),rows[0].freshness),("idle","observed"));
    // After an hour it is no longer listed.
    assert!(store.snapshot(t+3_600_000+10).unwrap().is_empty());
}
