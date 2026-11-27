use pygg_sync_agent::{managed_hooks as managed,setup};
use std::fs;
#[test]
fn managed_install_restores_exact_original_and_refuses_changed_file(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".cursor")).unwrap();
    let path=home.path().join(".cursor/hooks.json");
    let original=b"{\n  \"version\": 1, \"custom\": true, \"hooks\": {\"stop\":[{\"command\":\"existing\"}]}\n}";
    fs::write(&path,original).unwrap();
    let exe=home.path().join("pygg-sync-hook");
    let plan=setup::plan("cursor","cursor","posix",&exe,false).unwrap();
    let before=managed::inspect(home.path(),state.path(),&plan).unwrap();
    let installed=managed::install(home.path(),state.path(),&plan,before["digest"].as_str().unwrap()).unwrap();
    assert_eq!(installed["state"],"installed");
    let after=fs::read(&path).unwrap();
    let v:serde_json::Value=serde_json::from_slice(&after).unwrap();assert_eq!(v["custom"],true);assert_eq!(v["hooks"]["stop"][0]["command"],"existing");
    fs::write(&path,b"{}").unwrap();
    assert!(managed::restore(home.path(),state.path(),&plan,installed["digest"].as_str().unwrap()).is_err());
    fs::write(&path,after).unwrap();
    managed::restore(home.path(),state.path(),&plan,installed["digest"].as_str().unwrap()).unwrap();
    assert_eq!(fs::read(&path).unwrap(),original);
}
#[test]
fn refuses_duplicate_keys_and_unreviewed_changes(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".claude")).unwrap();
    let path=home.path().join(".claude/settings.json");
    let plan=setup::plan("claude-code","terminal","posix",&home.path().join("hook"),false).unwrap();
    fs::write(&path,b"{\"x\":1,\"x\":2}").unwrap();
    assert!(managed::inspect(home.path(),state.path(),&plan).is_err());
    fs::write(&path,b"{}").unwrap();
    let before=managed::inspect(home.path(),state.path(),&plan).unwrap();
    fs::write(&path,b"{\"other\":true}").unwrap();
    assert!(managed::install(home.path(),state.path(),&plan,before["digest"].as_str().unwrap()).is_err());
}
