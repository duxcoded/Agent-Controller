use std::io::{BufRead,BufReader,Write};
use std::process::{Command,Stdio};
use serde_json::{json,Value};

fn run(lines:&[Value],session:Option<&str>)->Vec<Value>{
    let mut cmd=Command::new(env!("CARGO_BIN_EXE_pygg-sync-hook"));
    cmd.arg("mcp-ask").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null())
        .env("PYGG_SYNC_COLLECTOR_TOKEN","x".repeat(40)).env("PYGG_SYNC_COLLECTOR_PORT","9");
    match session{Some(s)=>{cmd.env("PYGG_SYNC_ASK_SESSION",s);},None=>{cmd.env_remove("PYGG_SYNC_ASK_SESSION");}}
    let mut child=cmd.spawn().unwrap();
    let mut stdin=child.stdin.take().unwrap();
    for l in lines{writeln!(stdin,"{l}").unwrap();}
    drop(stdin);
    let out:Vec<Value>=BufReader::new(child.stdout.take().unwrap()).lines().map(|l|serde_json::from_str(&l.unwrap()).unwrap()).collect();
    child.wait().unwrap();out
}
fn call(id:u32,args:Value)->Value{json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":"ask_user","arguments":args}})}

#[test]
fn speaks_mcp_and_offers_one_tool(){
    let out=run(&[json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}),json!({"jsonrpc":"2.0","method":"notifications/initialized"}),json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),json!({"jsonrpc":"2.0","id":3,"method":"nope"})],Some("s1"));
    assert_eq!(out.len(),3,"notifications get no answer");
    assert_eq!(out[0]["result"]["protocolVersion"],"2025-06-18");
    assert_eq!(out[1]["result"]["tools"][0]["name"],"ask_user");
    assert_eq!(out[2]["error"]["code"],-32601);
}

#[test]
fn refuses_bad_questions_and_unknown_sessions_without_reaching_the_phone(){
    let good=json!({"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Red"}]}]});
    let bad=json!({"questions":[{"question":"Which?","options":[{"label":"a, b"},{"label":"c"}]}]});
    let out=run(&[call(1,bad)],Some("s1"));
    assert_eq!(out[0]["result"]["isError"],true);
    let out=run(&[call(1,good.clone())],None);
    assert_eq!(out[0]["result"]["isError"],true,"no session id from the agent");
    // No agent listening (port 9): the tool answers that nobody replied, it never hangs.
    let out=run(&[call(1,good)],Some("s1"));
    assert_eq!(out[0]["result"]["isError"],false);
    assert!(out[0]["result"]["content"][0]["text"].as_str().unwrap().contains("No answer"));
}
