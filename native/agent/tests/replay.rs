use pygg_sync_agent::{contract::Event,store::Store};
use pygg_sync_spool::Spool;
use serde_json::json;
use std::time::Duration;
use uuid::Uuid;
#[test]
fn replay_receipt_survives_commit_before_ack(){
    let dir=tempfile::tempdir().unwrap();
    let mut spool=Spool::open(&dir.path().join("spool.sqlite"),&"a".repeat(32),Duration::from_millis(100)).unwrap();
    let mut store=Store::open(&dir.path().join("state.sqlite")).unwrap();
    let device=Uuid::new_v4().to_string();
    let raw=json!({"version":1,"eventId":Uuid::new_v4().to_string(),"provider":"cursor","host":"cursor","nativeSessionHash":"b".repeat(64),"kind":"turn_started","observedAt":1000}).to_string();
    spool.enqueue(&raw,1000).unwrap();
    let first=spool.batch(1000,32).unwrap();
    let event=Event::parse(first.entries[0].payload.as_bytes(),1000).unwrap();
    assert_eq!(store.ingest(&event,&device,1000).unwrap().status,"accepted");
    let replay=spool.batch(1001,32).unwrap();
    let event=Event::parse(replay.entries[0].payload.as_bytes(),1001).unwrap();
    assert_eq!(store.ingest(&event,&device,1001).unwrap().status,"duplicate");
    spool.ack(&replay.entries[0]).unwrap();
    assert!(spool.batch(1001,32).unwrap().entries.is_empty());
    assert_eq!(store.snapshot(1001).unwrap()[0].seq,1);
}
