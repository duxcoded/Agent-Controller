use pygg_sync_hook::{clamp_summary,decision_output,normalize,permission_request,redact,tool_summary,MAX_SUMMARY};
use serde_json::{json,Value};

const NOW:i64=1767225600000;

#[test]
fn permission_request_carries_tool_and_redacted_summary_only(){
    let raw=json!({"hook_event_name":"PermissionRequest","session_id":"s1","cwd":"C:\\Users\\me\\src\\PyggSync",
        "tool_name":"Bash","tool_input":{"command":"curl -H 'Authorization: Bearer sk-live-abcdefghijklmnop1234567890' https://api.example.com","description":"secret plan"}});
    let r=permission_request("claude-code","terminal",&raw,NOW).unwrap();
    let v=serde_json::to_value(&r).unwrap();
    assert_eq!(v["tool"],"Bash");
    assert_eq!(v["event"]["kind"],"approval_requested");
    assert_eq!(v["event"]["project"],"PyggSync");
    let s=v["summary"].as_str().unwrap();
    assert!(s.starts_with("curl -H"),"{s}");
    assert!(!s.contains("abcdefghijklmnop"),"token masked: {s}");
    let text=v.to_string();
    assert!(!text.contains("secret plan")&&!text.contains("Users"),"no description, no full path");
    // Not a permission prompt, other providers, subagents: no request.
    assert!(permission_request("cursor","cursor",&raw,NOW).is_none());
    assert!(permission_request("claude-code","terminal",&json!({"hook_event_name":"PostToolUse","session_id":"s","tool_name":"Bash"}),NOW).is_none());
    let mut sub=raw.clone();sub["agent_id"]=json!("a1");
    assert!(permission_request("claude-code","terminal",&sub,NOW).is_none());
    // The observer path keeps ignoring PermissionRequest (shared fixture expects null).
    assert!(normalize("claude-code","terminal",None,&raw,NOW).is_none());
}

#[test]
fn summaries_per_tool(){
    assert_eq!(tool_summary("Edit",&json!({"file_path":"src/app.ts","old_string":"x"})),"src/app.ts");
    assert_eq!(tool_summary("WebFetch",&json!({"url":"https://docs.rs/x"})),"https://docs.rs/x");
    assert_eq!(tool_summary("mcp__github__create_issue",&json!({"title":"t"})),"","unknown tools show the name only");
    assert_eq!(tool_summary("Bash",&json!({"command":"echo a\nrm -rf b"})),"echo a rm -rf b","one line");
}

#[test]
fn redaction_rules(){
    for (input,leak) in [
        ("export API_KEY=abc123def456","abc123def456"),
        ("git push https://user:hunter2@github.com/x.git","hunter2"),
        ("mysql -p hunter2 db","hunter2"),
        ("tool --token abcdef","abcdef"),
        ("echo ghp_ABCDEFGHIJKLMNOPQRSTUVWX12345678","ghp_ABCDEFGHIJ"),
        ("curl -H 'authorization: Bearer xyz.abc.def'","xyz.abc.def"),
    ]{
        let out=redact(input);
        assert!(!out.contains(leak),"{input} -> {out}");
    }
    // Ordinary commands stay readable.
    assert_eq!(redact("npm test -- --watch=false"),"npm test -- --watch=false");
    assert_eq!(redact("cat C:/Users/me/projects/very-long-folder-name-123456789/file.rs"),"cat C:/Users/me/projects/very-long-folder-name-123456789/file.rs");
}

#[test]
fn summary_is_bounded_in_utf16_units(){
    let long="é".repeat(1000)+&"😀".repeat(400);
    let s=clamp_summary(&long);
    assert!(s.encode_utf16().count()<=MAX_SUMMARY);
    assert!(s.ends_with('…'));
}

#[test]
fn decision_json_matches_claude_code_schema(){
    let allow:Value=serde_json::from_str(&decision_output("allow").unwrap()).unwrap();
    assert_eq!(allow,json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}));
    let deny:Value=serde_json::from_str(&decision_output("deny").unwrap()).unwrap();
    assert_eq!(deny["hookSpecificOutput"]["decision"]["behavior"],"deny");
    assert!(deny["hookSpecificOutput"]["decision"]["message"].as_str().unwrap().contains("phone"));
    assert!(decision_output("maybe").is_none());
}

#[test]
fn ask_user_question_goes_to_the_phone_and_answers_come_back_as_updated_input(){
    use pygg_sync_hook::{decision_output_with,questions_for_phone};
    let input=json!({"questions":[
        {"question":"Which framework?","header":"Framework","multiSelect":false,"options":[{"label":"React","description":"Component library"},{"label":"Vue","description":"Progressive"}]},
        {"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"Lint","description":""},{"label":"Tests","description":"unit"}]}]});
    let raw=json!({"hook_event_name":"PermissionRequest","session_id":"s","tool_name":"AskUserQuestion","tool_input":input});
    let r=serde_json::to_value(permission_request("claude-code","terminal",&raw,NOW).unwrap()).unwrap();
    assert_eq!(r["tool"],"AskUserQuestion");
    assert_eq!(r["questions"][1]["options"][1]["label"],"Tests");
    // Allow with answers: the original input is echoed with `answers` added.
    let answers=json!({"Which framework?":"React","Which checks?":"Lint, Tests"});
    let out:Value=serde_json::from_str(&decision_output_with("allow",Some(&answers),Some(&input)).unwrap()).unwrap();
    let d=&out["hookSpecificOutput"]["decision"];
    assert_eq!(d["behavior"],"allow");
    assert_eq!(d["updatedInput"]["questions"],input["questions"]);
    assert_eq!(d["updatedInput"]["answers"],answers);
    assert!(decision_output_with("allow",Some(&json!({"Which framework?":1})),Some(&input)).is_none(),"bad answers: no decision");
    // Questions the phone cannot show faithfully stay on the PC.
    for bad in [json!({"questions":[]}),
        json!({"questions":[{"question":"Q?","header":"","options":[{"label":"a, b","description":""}]}]}),
        json!({"questions":[{"question":"Q?","header":"","options":[{"label":"x".repeat(61),"description":""}]}]}),
        json!({"questions":[{"question":"token=abc123def456 ?","header":"","options":[{"label":"ok","description":""}]}]})]{
        assert!(questions_for_phone(&bad).is_none(),"{bad}");
        let raw=json!({"hook_event_name":"PermissionRequest","session_id":"s","tool_name":"AskUserQuestion","tool_input":bad});
        assert!(permission_request("claude-code","terminal",&raw,NOW).is_none());
    }
}

#[test]
fn codex_and_cursor_permission_requests(){
    use pygg_sync_hook::{decision_output_for,no_decision_output};
    let codex=json!({"hook_event_name":"PermissionRequest","session_id":"c1","cwd":"/work/api","tool_name":"Bash","tool_input":{"command":["git","push","--force"]}});
    let v=serde_json::to_value(permission_request("codex","terminal",&codex,NOW).unwrap()).unwrap();
    assert_eq!((v["tool"].as_str(),v["summary"].as_str(),v["event"]["provider"].as_str()),(Some("Bash"),Some("git push --force"),Some("codex")));
    let patch=json!({"hook_event_name":"PermissionRequest","session_id":"c1","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: src/a.rs\n@@\n*** Add File: src/b.rs\n*** End Patch"}});
    assert_eq!(serde_json::to_value(permission_request("codex","terminal",&patch,NOW).unwrap()).unwrap()["summary"],"src/a.rs, src/b.rs");
    let allow:Value=serde_json::from_str(&decision_output_for("codex","allow",None,None).unwrap()).unwrap();
    assert_eq!(allow["hookSpecificOutput"]["decision"]["behavior"],"allow");
    assert_eq!(no_decision_output("codex"),"{}");

    let shell=json!({"hook_event_name":"beforeShellExecution","conversation_id":"k1","workspace_roots":["/work/site"],"command":"rm -rf build","cwd":"/work/site"});
    let v=serde_json::to_value(permission_request("cursor","cursor",&shell,NOW).unwrap()).unwrap();
    assert_eq!((v["tool"].as_str(),v["summary"].as_str(),v["event"]["project"].as_str()),(Some("Shell"),Some("rm -rf build"),Some("site")));
    let mcp=json!({"hook_event_name":"beforeMCPExecution","conversation_id":"k1","mcp_server_name":"github","tool_name":"create_issue"});
    assert_eq!(serde_json::to_value(permission_request("cursor","cursor",&mcp,NOW).unwrap()).unwrap()["tool"],"mcp:github");
    assert_eq!(decision_output_for("cursor","allow",None,None).unwrap(),r#"{"permission":"allow"}"#);
    let deny:Value=serde_json::from_str(&decision_output_for("cursor","deny",None,None).unwrap()).unwrap();
    assert_eq!(deny["permission"],"deny");
    assert_eq!(no_decision_output("cursor"),r#"{"permission":"ask"}"#,"no phone answer: Cursor asks on the PC");
    // Monitoring events of Cursor are not permission requests.
    assert!(permission_request("cursor","cursor",&json!({"hook_event_name":"stop","conversation_id":"k1","status":"completed"}),NOW).is_none());
}

#[test]
fn claude_usage_from_status_line_input(){
    use pygg_sync_hook::{claude_quota,statusline_text};
    let input=json!({"session_id":"s","rate_limits":{"five_hour":{"used_percentage":33.6,"resets_at":1795600000},"seven_day":{"used_percentage":12.0,"resets_at":1796000000}}});
    let q=claude_quota(&input,NOW).unwrap();
    assert_eq!(q["provider"],"claude-code");
    assert_eq!(q["windows"][0],json!({"slot":"five_hour","usedPercent":34,"windowMinutes":300,"resetsAt":1795600000}));
    assert_eq!(q["windows"][1]["slot"],"seven_day");
    assert_eq!(statusline_text(&input),"5h 34% · 7d 12%");
    assert!(claude_quota(&json!({"session_id":"s"}),NOW).is_none(),"API-key users have no limits");
    assert_eq!(statusline_text(&json!({})),"");
}
