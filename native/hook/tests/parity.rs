use pygg_sync_hook::{normalize,neutral_output};
use serde_json::Value;
#[test]
fn shared_normalization_fixtures(){
    let fixtures:Vec<Value>=serde_json::from_str(include_str!("../../../tests/fixtures/hook-parity.json")).unwrap();
    for f in fixtures{
        let event=normalize(f["provider"].as_str().unwrap(),f["host"].as_str().unwrap(),f["eventName"].as_str(),&f["raw"],1767225600000);
        let actual=event.map(|e|serde_json::to_value(e).unwrap()).unwrap_or(Value::Null);
        assert_eq!(actual.get("kind").and_then(Value::as_str),f["expected"].as_str(),"{}",f["provider"]);
        if !actual.is_null(){
            assert_eq!(actual["nativeSessionHash"].as_str().unwrap().len(),64);
            assert!(actual.get("prompt").is_none());
            assert!(!actual.to_string().contains("secret"));
        }
    }
}
#[test]
fn neutral_provider_output(){
    assert_eq!(neutral_output("windsurf",None),"");
    assert_eq!(neutral_output("antigravity",Some("Stop")),r#"{"decision":"stop"}"#);
    assert_eq!(neutral_output("claude-code",Some("PermissionRequest")),"{}");
}
#[test]
fn display_metadata_and_waiting_notifications(){
    let now=1767225600000;
    let ev=|raw:Value|normalize("claude-code","terminal",None,&raw,now).map(|e|serde_json::to_value(e).unwrap());
    // Folder name and tool name for display; the full path only in `workdir`, which the local
    // agent keeps on the PC (projects.rs). No arguments or output leave the hook.
    let v=ev(serde_json::json!({"hook_event_name":"PostToolUse","session_id":"s","cwd":"C:\\Users\\me\\src\\PyggSync","tool_name":"Edit","tool_input":{"file_path":"secret.txt"}})).unwrap();
    assert_eq!((v["kind"].as_str(),v["project"].as_str(),v["activity"].as_str()),(Some("tool_activity"),Some("PyggSync"),Some("Edit")));
    assert_eq!(v["workdir"],"C:\\Users\\me\\src\\PyggSync");
    let mut without=v.clone();without.as_object_mut().unwrap().remove("workdir");
    assert!(!v.to_string().contains("secret")&&!without.to_string().contains("Users"));
    let v=ev(serde_json::json!({"hook_event_name":"PostToolUse","session_id":"s","cwd":"/home/me/app/","tool_name":"mcp__github__create_issue"})).unwrap();
    assert_eq!((v["project"].as_str(),v["activity"].as_str()),(Some("app"),Some("mcp:github")));
    let v=ev(serde_json::json!({"hook_event_name":"Notification","session_id":"s","message":"Claude needs your permission to use Bash"})).unwrap();
    assert_eq!(v["kind"],"approval_requested");assert!(v.get("activity").is_none());
    let v=ev(serde_json::json!({"hook_event_name":"Notification","session_id":"s","notification_type":"idle_prompt","message":"Claude is waiting for your input"})).unwrap();
    assert_eq!(v["kind"],"input_requested");
    assert!(ev(serde_json::json!({"hook_event_name":"Notification","session_id":"s","message":"Something else"})).is_none());
    // Unsafe tool names and drive roots are dropped, the event itself is kept.
    let v=ev(serde_json::json!({"hook_event_name":"PostToolUse","session_id":"s","cwd":"C:\\","tool_name":"rm -rf /"})).unwrap();
    assert!(v.get("project").is_none()&&v.get("activity").is_none());
    let v=normalize("cursor","cursor",None,&serde_json::json!({"hook_event_name":"postToolUse","conversation_id":"c","workspace_roots":["/work/site"],"tool_name":"Shell"}),now).map(|e|serde_json::to_value(e).unwrap()).unwrap();
    assert_eq!((v["project"].as_str(),v["activity"].as_str()),(Some("site"),Some("Shell")));
    // Cursor on Windows sends "/f:/work/site": the workdir must be a real absolute path.
    let v=normalize("cursor","cursor",None,&serde_json::json!({"hook_event_name":"beforeSubmitPrompt","conversation_id":"c","workspace_roots":["/f:/work/site"]}),now).map(|e|serde_json::to_value(e).unwrap()).unwrap();
    assert_eq!(v["project"].as_str(),Some("site"));
    let w=v["workdir"].as_str().unwrap();
    assert_eq!(w,if cfg!(windows){"f:\\work\\site"}else{"f:/work/site"});
    if cfg!(windows){assert!(std::path::Path::new(w).is_absolute());}
    assert_eq!(pygg_sync_hook::cursor_root("/c:"),if cfg!(windows){"c:\\"}else{"c:/"});
    assert_eq!(pygg_sync_hook::cursor_root("/work/site"),"/work/site");
}

#[test]
fn claude_style_agents_map_to_the_same_session_states(){
    let now=1767225600000;
    let kind=|p:&str,h:&str,e:Option<&str>,raw:Value|normalize(p,h,e,&raw,now).map(|x|serde_json::to_value(x).unwrap()["kind"].as_str().unwrap().to_string());
    let j=|name:&str|serde_json::json!({"hook_event_name":name,"session_id":"s1","cwd":"/work/site","tool_name":"run_shell_command"});
    // Gemini CLI
    for (e,k) in [("SessionStart","session_discovered"),("BeforeAgent","turn_started"),("AfterTool","tool_activity"),("AfterAgent","turn_ended"),("SessionEnd","source_disconnected")]{
        assert_eq!(kind("gemini-cli","terminal",None,j(e)).as_deref(),Some(k),"gemini {e}");
    }
    let mut n=j("Notification");n["notification_type"]="ToolPermission".into();
    assert_eq!(kind("gemini-cli","terminal",None,n).as_deref(),Some("approval_requested"));
    assert_eq!(kind("gemini-cli","terminal",None,j("BeforeModel")),None);
    // Qwen Code, Factory Droid, Kiro (Claude's event names)
    for p in ["qwen-code","droid"]{
        for (e,k) in [("SessionStart","session_discovered"),("UserPromptSubmit","turn_started"),("PostToolUse","tool_activity"),("Stop","turn_ended"),("SessionEnd","source_disconnected")]{
            assert_eq!(kind(p,"terminal",None,j(e)).as_deref(),Some(k),"{p} {e}");
        }
        let mut sub=j("Stop");sub["agent_id"]="a".into();
        assert_eq!(kind(p,"terminal",None,sub),None,"subagents ignored");
    }
    assert_eq!(kind("qwen-code","terminal",None,j("StopFailure")).as_deref(),Some("failed"));
    assert_eq!(kind("droid","terminal",None,j("SubagentStop")),None);
    // Kiro: the event comes from the command line when stdin does not name it.
    assert_eq!(kind("kiro","kiro",Some("Stop"),serde_json::json!({"session_id":"s1","cwd":"/work/site"})).as_deref(),Some("turn_ended"));
    assert_eq!(kind("kiro","kiro",None,j("agentSpawn")).as_deref(),Some("session_discovered"));
    // Unknown hosts are refused.
    assert_eq!(kind("gemini-cli","vscode",None,j("SessionStart")),None);
    // Kiro and Droid add stdout to the agent's context: nothing is printed.
    assert_eq!(neutral_output("kiro",None),"");assert_eq!(neutral_output("droid",None),"");
    assert_eq!(neutral_output("gemini-cli",None),"{}");
}
#[test]
fn qwen_and_kiro_permission_requests_reach_the_phone(){
    let now=1767225600000;
    let q=serde_json::json!({"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"/work/site","tool_name":"run_shell_command","tool_input":{"command":"rm -rf build"}});
    assert!(pygg_sync_hook::permission_request("qwen-code","terminal",&q,now).is_some());
    let k=serde_json::json!({"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"/work/site","tool_name":"execute_bash","tool_input":{"command":"npm publish --token=abcdef1234567890abcdef12"}});
    let r=pygg_sync_hook::permission_request("kiro","kiro",&k,now).unwrap();
    assert_eq!(r.tool,"execute_bash");assert!(r.summary.starts_with("npm publish")&&!r.summary.contains("abcdef1234"));
    assert_eq!(pygg_sync_hook::no_decision_output("kiro"),"");
    assert!(pygg_sync_hook::permission_request("droid","terminal",&q,now).is_none(),"Droid has no PermissionRequest");
    assert!(pygg_sync_hook::permission_request("gemini-cli","terminal",&q,now).is_none());
}

#[test]
fn cursor_running_claude_hooks_is_not_a_second_session(){
    let now=1767225600000;
    let raw=serde_json::json!({"hook_event_name":"Stop","session_id":"s","cwd":"/w","cursor_version":"3.18.9"});
    assert!(normalize("claude-code","terminal",None,&raw,now).is_none());
    let raw=serde_json::json!({"hook_event_name":"Stop","session_id":"s","cwd":"/w"});
    assert!(normalize("claude-code","terminal",None,&raw,now).is_some());
}
#[test]
fn plugin_and_snake_case_events(){
    let now=1767225600000;
    let k=|p:&str,e:&str|normalize(p,"terminal",None,&serde_json::json!({"hook_event_name":e,"session_id":"s","cwd":"/w","notification_type":"permission_prompt"}),now).map(|x|serde_json::to_value(x).unwrap()["kind"].as_str().unwrap().to_string());
    for p in ["opencode","kilo-code","pi","grok","qoder","kimi"]{
        assert_eq!(k(p,"SessionStart").as_deref(),Some("session_discovered"),"{p}");
        assert_eq!(k(p,"Stop").as_deref(),Some("turn_ended"),"{p}");
    }
    assert_eq!(k("grok","session_start").as_deref(),Some("session_discovered"));
    assert_eq!(k("opencode","Notification").as_deref(),Some("approval_requested"));
    assert_eq!(k("kimi","Interrupt").as_deref(),Some("interrupted"));
    assert_eq!(k("opencode","StopFailure").as_deref(),Some("failed"));
}

#[test]
fn cursor_input_with_a_byte_order_mark_is_read(){
    // Cursor on Windows: `$OutputEncoding = UTF8; Get-Content … | & { $input | hook }` adds a BOM.
    let mut bytes=b"\xEF\xBB\xBF\xEF\xBB\xBF".to_vec();
    bytes.extend_from_slice(br#"{"hook_event_name":"beforeSubmitPrompt","conversation_id":"6f1c2a9e-0000-4000-8000-1234567890ab","workspace_roots":["/c:/x"]}"#);
    bytes.extend_from_slice(b"\r\n");
    let raw=pygg_sync_hook::parse_input(&bytes).expect("BOM input parses");
    assert!(pygg_sync_hook::normalize("cursor","cursor",None,&raw,1_700_000_000_000).is_some());
    assert!(pygg_sync_hook::parse_input(b"\xEF\xBB\xBFnot json").is_none());
}

#[test]
fn projects_are_named_after_the_repository_not_a_subfolder(){
    let repo=tempfile::tempdir().unwrap();
    std::fs::create_dir(repo.path().join(".git")).unwrap();
    let sub=repo.path().join("apps").join("desktop-ui").join("src");std::fs::create_dir_all(&sub).unwrap();
    assert_eq!(pygg_sync_hook::repo_root(sub.to_str().unwrap()),repo.path().to_string_lossy());
    let raw=serde_json::json!({"hook_event_name":"PostToolUse","session_id":"s","cwd":sub.to_str().unwrap(),"tool_name":"Edit"});
    let v=serde_json::to_value(normalize("claude-code","terminal",None,&raw,1767225600000).unwrap()).unwrap();
    assert_eq!(v["project"].as_str(),repo.path().file_name().and_then(|n|n.to_str()));
    assert_eq!(v["workdir"].as_str(),sub.to_str(),"workdir stays where the agent is");
    // Outside any repository: the folder itself.
    let plain=tempfile::tempdir().unwrap();
    assert_eq!(pygg_sync_hook::repo_root(plain.path().to_str().unwrap()),plain.path().to_string_lossy());
}

#[test]
fn worktree_sessions_are_named_after_the_main_checkout(){
    // A real linked worktree, as `git worktree add` makes it (Claude Code, Codex and others use these).
    let base=tempfile::tempdir().unwrap();
    let main=base.path().join("MyProject");std::fs::create_dir(&main).unwrap();
    let git=|args:&[&str],dir:&std::path::Path|std::process::Command::new("git").args(args).current_dir(dir).output();
    let have_git=git(&["init","-q"],&main).is_ok_and(|o|o.status.success())
        &&git(&["-c","user.email=t@e.st","-c","user.name=t","commit","-q","--allow-empty","-m","x"],&main).is_ok_and(|o|o.status.success());
    let wt=main.join(".claude").join("worktrees").join("trusting-elbakyan-e6e16c");
    if have_git&&git(&["worktree","add","-q",wt.to_str().unwrap()],&main).is_ok_and(|o|o.status.success()){
        let sub=wt.join("apps");std::fs::create_dir_all(&sub).unwrap();
        let raw=serde_json::json!({"hook_event_name":"PostToolUse","session_id":"s","cwd":sub.to_str().unwrap(),"tool_name":"Edit"});
        let v=serde_json::to_value(normalize("claude-code","terminal",None,&raw,1767225600000).unwrap()).unwrap();
        assert_eq!(v["project"].as_str(),Some("MyProject"));
        assert_eq!(v["workdir"].as_str(),sub.to_str(),"workdir stays in the worktree");
    }
    // The same shape written by hand, with a relative gitdir (git also writes those).
    let other=tempfile::tempdir().unwrap();
    let repo=other.path().join("Repo");std::fs::create_dir_all(repo.join(".git").join("worktrees").join("feature")).unwrap();
    let tree=other.path().join("feature");std::fs::create_dir(&tree).unwrap();
    std::fs::write(tree.join(".git"),"gitdir: ../Repo/.git/worktrees/feature\n").unwrap();
    assert_eq!(pygg_sync_hook::project_name(&pygg_sync_hook::main_checkout(tree.to_str().unwrap())).as_deref(),Some("Repo"));
    // A submodule keeps its own name; a repository and a plain folder are unchanged.
    let module=other.path().join("vendor-lib");std::fs::create_dir(&module).unwrap();
    std::fs::write(module.join(".git"),"gitdir: ../Repo/.git/modules/vendor-lib\n").unwrap();
    assert_eq!(pygg_sync_hook::main_checkout(module.to_str().unwrap()),module.to_string_lossy());
    assert_eq!(pygg_sync_hook::main_checkout(repo.to_str().unwrap()),repo.to_string_lossy());
    assert_eq!(pygg_sync_hook::main_checkout(other.path().to_str().unwrap()),other.path().to_string_lossy());
    // Garbage in the .git file changes nothing.
    let odd=other.path().join("odd");std::fs::create_dir(&odd).unwrap();std::fs::write(odd.join(".git"),"not a gitdir line").unwrap();
    assert_eq!(pygg_sync_hook::main_checkout(odd.to_str().unwrap()),odd.to_string_lossy());
}
