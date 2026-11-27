use pygg_sync_agent::setup;
use serde_json::json;
#[test]
fn native_plan_and_review_preserve_other_settings(){
    let path=if cfg!(windows){std::path::Path::new("C:\\Pygg Sync\\pygg-sync-hook.exe")}else{std::path::Path::new("/opt/Pygg Sync/pygg-sync-hook")};
    let plan=setup::plan("cursor","cursor","posix",path,false).unwrap();
    let original=json!({"version":1,"secret":"hidden","hooks":{"stop":[{"command":"other"}]}});
    let reviewed=setup::review(&original.to_string(),&plan,"install").unwrap();
    assert_eq!(reviewed["changed"],true);
    assert!(!reviewed.to_string().contains("hidden"));
    let installed=json!({"version":1,"hooks":plan["config"]["hooks"]});
    assert_eq!(setup::review(&installed.to_string(),&plan,"install").unwrap()["changed"],false);
    assert_eq!(setup::review(&installed.to_string(),&plan,"remove").unwrap()["changed"],true);
    assert!(setup::review(r#"{"version":2}"#,&plan,"install").is_err());
    assert!(setup::review(r#"{"__proto__":{}}"#,&plan,"install").is_err());
    assert!(setup::plan("cursor","terminal","posix",path,false).is_err());
}
fn claude_command(plan:&serde_json::Value)->String{
    plan["config"]["hooks"]["Stop"][0]["hooks"][0]["command"].as_str().unwrap().to_string()
}
#[test]
fn claude_code_hook_is_posix_fail_open_without_verbatim_prefix(){
    let path=if cfg!(windows){std::path::Path::new(r"\\?\C:\Users\me\AppData\Local\Pygg Sync\runtime\pygg-sync-hook.exe")}else{std::path::Path::new("/opt/Pygg Sync/pygg-sync-hook")};
    // Desktop UI defaults to PowerShell on Windows; Claude Code still runs hooks through bash.
    let plan=setup::plan("claude-code","terminal","powershell",path,false).unwrap();
    assert_eq!(plan["shell"],"posix");
    let cmd=claude_command(&plan);
    assert!(!cmd.starts_with('&'),"{cmd}");
    assert!(!cmd.contains(r"\?\"),"{cmd}");
    assert!(cmd.ends_with(" claude-code terminal || true"),"{cmd}");
    if cfg!(windows){assert!(cmd.starts_with("'C:/Users/me/AppData/Local/Pygg Sync/runtime/pygg-sync-hook.exe'"),"{cmd}");}
}
#[test]
fn powershell_and_event_commands_are_fail_open(){
    let path=if cfg!(windows){std::path::Path::new(r"C:\Pygg Sync\pygg-sync-hook.exe")}else{std::path::Path::new("/opt/Pygg Sync/pygg-sync-hook")};
    let cursor=setup::plan("cursor","cursor","powershell",path,false).unwrap();
    let c=cursor["config"]["hooks"]["stop"][0]["command"].as_str().unwrap();
    assert!(c.starts_with("& '")&&c.ends_with(" cursor cursor; exit 0"),"{c}");
    let copilot=setup::plan("github-copilot","terminal","posix",path,false).unwrap();
    let c=copilot["config"]["hooks"]["agentStop"][0]["command"].as_str().unwrap();
    assert!(c.ends_with(" github-copilot terminal agentStop || true"),"{c}");
    assert!(setup::plan("cursor","cursor","cmd",path,false).is_err());
}
/// Executes the generated command with a missing binary (e.g. app uninstalled): must exit 0, never 2.
#[test]
fn missing_hook_binary_does_not_block_in_bash(){
    let Ok(bash)=which_bash() else{eprintln!("bash not found; skipped");return;};
    let dir=tempfile::tempdir().unwrap();
    let missing=dir.path().join(if cfg!(windows){"pygg-sync-hook.exe"}else{"pygg-sync-hook"});
    let cmd=claude_command(&setup::plan("claude-code","terminal","posix",&missing,false).unwrap());
    let out=std::process::Command::new(bash).arg("-c").arg(&cmd).stdin(std::process::Stdio::null()).output().unwrap();
    assert_eq!(out.status.code(),Some(0),"cmd={cmd} stderr={}",String::from_utf8_lossy(&out.stderr));
}
fn which_bash()->Result<std::path::PathBuf,()>{
    if let Ok(p)=std::env::var("CLAUDE_CODE_GIT_BASH_PATH"){return Ok(p.into());}
    for c in [r"C:\Program Files\Git\bin\bash.exe","/bin/bash","/usr/bin/bash"]{let p=std::path::PathBuf::from(c);if p.is_file(){return Ok(p);}}
    Err(())
}
