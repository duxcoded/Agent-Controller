//! Test double for `claude -p … --output-format stream-json` (used by tests/control.rs).
//! Prints an init line, a tool use, a text reply and a result. A prompt containing "sleep"
//! waits 30 s before the result so tests can stop it; "fail" ends with an error result.
use std::io::Write;
fn main(){
    let args:Vec<String>=std::env::args().skip(1).collect();
    // The prompt comes last, after `--` (control.rs), so a prompt starting with "-" stays text.
    let prompt=args.iter().position(|a|a=="--").and_then(|i|args.get(i+1)).cloned().unwrap_or_default();
    let session=args.iter().position(|a|a=="--resume").and_then(|i|args.get(i+1)).cloned().unwrap_or_else(||"fake-session-1".into());
    let cwd=std::env::current_dir().map(|p|p.display().to_string()).unwrap_or_default();
    let mut out=std::io::stdout();
    let line=|out:&mut std::io::Stdout,v:serde_json::Value|{let _=writeln!(out,"{v}");let _=out.flush();};
    line(&mut out,serde_json::json!({"type":"system","subtype":"init","session_id":session,"cwd":cwd}));
    line(&mut out,serde_json::json!({"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}));
    line(&mut out,serde_json::json!({"type":"assistant","message":{"content":[{"type":"text","text":format!("Working on: {prompt}")}]}}));
    if prompt.contains("sleep"){std::thread::sleep(std::time::Duration::from_secs(30));}
    if prompt.contains("limit"){
        line(&mut out,serde_json::json!({"type":"system","subtype":"api_retry","error":"rate_limit"}));
        line(&mut out,serde_json::json!({"type":"result","subtype":"error_during_execution","is_error":true,"result":"Claude AI usage limit reached|1900000000","session_id":session}));
        return;
    }
    let error=prompt.contains("fail");
    line(&mut out,serde_json::json!({"type":"result","subtype":if error{"error_during_execution"}else{"success"},"is_error":error,"result":format!("Done: {prompt} token=abc123def456"),"session_id":session}));
}
