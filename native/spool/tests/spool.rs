use pygg_sync_spool::Spool;
use serde_json::json;
use std::time::Duration;
use uuid::Uuid;
fn payload(now:i64)->String{json!({"version":1,"eventId":Uuid::new_v4().to_string(),"provider":"cursor","host":"cursor","nativeSessionHash":"a".repeat(64),"kind":"turn_started","observedAt":now}).to_string()}
#[test]
fn survives_reopen_and_rejects_rotated_token(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("spool.sqlite");let token="s".repeat(32);
    let mut spool=Spool::open(&path,&token,Duration::from_millis(100)).unwrap();
    let raw=payload(1000);
    assert_eq!(spool.enqueue(&raw,1000).unwrap(),"queued");
    assert_eq!(spool.enqueue(&raw,1000).unwrap(),"duplicate");
    drop(spool);
    let spool=Spool::open(&path,&token,Duration::from_millis(100)).unwrap();
    let batch=spool.batch(1001,32).unwrap();assert_eq!(batch.entries.len(),1);
    spool.ack(&batch.entries[0]).unwrap();assert!(spool.batch(1001,32).unwrap().entries.is_empty());
    drop(spool);
    let mut spool=Spool::open(&path,&token,Duration::from_millis(100)).unwrap();spool.enqueue(&raw,1000).unwrap();drop(spool);
    let spool=Spool::open(&path,&"n".repeat(32),Duration::from_millis(100)).unwrap();
    let batch=spool.batch(1001,32).unwrap();assert!(batch.entries.is_empty());assert_eq!(batch.discarded,1);
}
#[test]
fn expiry_and_raw_content_rejected(){
    let dir=tempfile::tempdir().unwrap();let mut spool=Spool::open(&dir.path().join("s.sqlite"),&"s".repeat(32),Duration::from_millis(100)).unwrap();
    let raw=payload(1000);spool.enqueue(&raw,1000).unwrap();
    let mut invalid:serde_json::Value=serde_json::from_str(&raw).unwrap();invalid["prompt"]=json!("secret");
    assert!(spool.enqueue(&invalid.to_string(),1000).is_err());
    assert_eq!(spool.batch(121000,32).unwrap().discarded,1);
}
