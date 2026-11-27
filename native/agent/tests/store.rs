use pygg_sync_agent::{contract::Event,store::Store,local,relay};
use serde_json::json;
use uuid::Uuid;
fn event(kind:&str,at:i64,turn:&str)->Event{
    Event::parse(serde_json::to_vec(&json!({"version":1,"eventId":Uuid::new_v4().to_string(),"provider":"windsurf","host":"windsurf","nativeSessionHash":"a".repeat(64),"kind":kind,"observedAt":at,"nativeTurnHash":turn.repeat(64)})).unwrap().as_slice(),at).unwrap()
}
#[test]
fn durable_receipts_and_late_turns(){
    let dir=tempfile::tempdir().unwrap();let db=dir.path().join("sessions.sqlite");
    let device=Uuid::new_v4().to_string();
    let start=event("turn_started",1000,"b");
    let mut store=Store::open(&db).unwrap();
    assert_eq!(store.ingest(&start,&device,1000).unwrap().status,"accepted");
    assert_eq!(store.ingest(&start,&device,1000).unwrap().status,"duplicate");
    let mut conflict=start.clone();conflict.kind="failed".into();
    assert_eq!(store.ingest(&conflict,&device,1000).unwrap().status,"conflict");
    store.ingest(&event("turn_started",2000,"c"),&device,2000).unwrap();
    assert_eq!(store.ingest(&event("turn_ended",3000,"b"),&device,3000).unwrap().status,"out_of_order");
    assert_eq!(store.snapshot(3000).unwrap()[0].status,"running");
    store.ingest(&event("turn_ended",4000,"c"),&device,4000).unwrap();
    assert_eq!(store.snapshot(4000).unwrap()[0].status,"idle");
    drop(store);
    let store=Store::open(&db).unwrap();
    assert_eq!(store.snapshot(4001).unwrap()[0].status,"unknown");
    assert_eq!(store.snapshot(4001).unwrap()[0].last_known_status,"idle");
}
#[test]
fn local_lock_and_identity(){
    let dir=tempfile::tempdir().unwrap();
    let lock=local::acquire_lock(dir.path()).unwrap();
    assert!(local::acquire_lock(dir.path()).is_err());
    let id=local::device_id(dir.path()).unwrap();
    assert_eq!(local::device_id(dir.path()).unwrap(),id);
    drop(lock);
    assert!(local::acquire_lock(dir.path()).is_ok());
}
#[test]
fn local_relay_only(){
    assert!(relay::endpoint("http://127.0.0.1:8787").is_ok());
    for value in ["https://example.com","http://localhost:8787","http://127.0.0.1:8787/other","http://127.0.0.1:8787/?x=1"]{assert!(relay::endpoint(value).is_err());}
}

#[test]
fn unknown_schema_refused(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("future.sqlite");
    let db=rusqlite::Connection::open(&path).unwrap();db.execute_batch("PRAGMA user_version=99").unwrap();drop(db);
    assert!(Store::open(&path).is_err());
}
