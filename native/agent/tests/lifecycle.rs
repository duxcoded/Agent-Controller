use pygg_sync_agent::local;
#[test]
fn lock_released_when_owner_dropped(){
    let dir=tempfile::tempdir().unwrap();
    let first=local::acquire_lock(dir.path()).unwrap();
    assert!(local::acquire_lock(dir.path()).is_err());
    drop(first);
    assert!(local::acquire_lock(dir.path()).is_ok());
}
