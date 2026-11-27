use pygg_sync_agent::quota::{Quota,Window,load_cache,save_cache};

fn reading(provider:&str,observed_at:i64,slot:&str)->Quota{
    Quota{provider:provider.into(),observed_at,ordinary_usage_allowed:None,windows:vec![Window{slot:slot.into(),used_percent:40,window_minutes:Some(300),resets_at:Some(1_800_000_000)}]}
}

#[test]
fn readings_survive_a_restart_until_they_expire(){
    let dir=tempfile::tempdir().unwrap();
    let now=1_795_680_000_000;
    save_cache(dir.path(),&[reading("codex",now-60_000,"primary"),reading("kiro",now-3*86_400_000,"monthly")]);
    let back=load_cache(dir.path(),now);
    assert_eq!(back.len(),2);
    assert_eq!(back["codex"].windows[0].used_percent,40);
    // 7 h later the Codex reading (6 h) is gone, the monthly Kiro one (7 days) is kept.
    let later=load_cache(dir.path(),now+7*3_600_000);
    assert!(later.contains_key("kiro")&&!later.contains_key("codex"));
    // A broken or missing file is an empty cache.
    std::fs::write(dir.path().join("quota-cache.json"),b"{nope").unwrap();
    assert!(load_cache(dir.path(),now).is_empty());
    assert!(load_cache(&dir.path().join("missing"),now).is_empty());
}
