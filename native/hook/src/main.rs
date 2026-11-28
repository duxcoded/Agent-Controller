use pygg_sync_hook::{normalize, neutral_output, permission_request, decision_output_for, no_decision_output, claude_quota, statusline_text, ApprovalRequest, Observation};
use std::{io::{self, Read, Write},net::{TcpStream,SocketAddr,Ipv4Addr,SocketAddrV4},time::{Duration,SystemTime,UNIX_EPOCH}};
use pygg_sync_spool::Spool;
const MAX_INPUT:u64=1024*1024;
const IO_TIMEOUT:Duration=Duration::from_millis(350);
enum Delivery{Delivered,Rejected,Retryable}
fn deliver(body:&str,token:&str,port:u16)->Delivery{
    let attempt=||->Option<Delivery>{
        let address=SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST,port));
        let mut stream=TcpStream::connect_timeout(&address,IO_TIMEOUT).ok()?;
        stream.set_write_timeout(Some(IO_TIMEOUT)).ok()?;stream.set_read_timeout(Some(IO_TIMEOUT)).ok()?;
        let header=format!("POST /v1/observe HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len());
        stream.write_all(header.as_bytes()).ok()?;stream.write_all(body.as_bytes()).ok()?;
        let mut response=Vec::new();let mut buffer=[0u8;128];
        // Bound status line parsing; no provider content is returned.
        while response.len()<256{
            let n=stream.read(&mut buffer).ok()?;if n==0{break;}
            response.extend_from_slice(&buffer[..n]);if response.contains(&b'\n'){break;}
        }
        let line=std::str::from_utf8(response.split(|b|*b==b'\n').next()?).ok()?;
        let code=line.split_whitespace().nth(1)?.parse::<u16>().ok()?;
        Some(match code{200..=299=>Delivery::Delivered,429|500..=599=>Delivery::Retryable,_=>Delivery::Rejected})
    };
    attempt().unwrap_or(Delivery::Retryable)
}
fn credentials()->Option<(String,u16)>{
    let token=match std::env::var("PYGG_SYNC_COLLECTOR_TOKEN"){
        Ok(token)=>token,
        Err(std::env::VarError::NotPresent)=>pygg_sync_vault::collector().ok()??,
        Err(_)=>return None,
    };
    if token.len()<32||token.len()>512||!token.bytes().all(|b|b.is_ascii_graphic()){return None;}
    let port=std::env::var("PYGG_SYNC_COLLECTOR_PORT").unwrap_or_else(|_|"8788".into()).parse::<u16>().ok().filter(|p|*p!=0)?;
    Some((token,port))
}
/// Upper bound for waiting on the phone; the settings.json entry allows a little more (330 s).
const APPROVAL_WAIT:Duration=Duration::from_secs(305);
/// Ask the local agent; it answers at once when the user is not away. Returns the phone's
/// decision ("allow"/"deny") or None, in which case Claude Code shows its normal dialog.
fn request_approval(request:&ApprovalRequest)->Option<(String,Option<serde_json::Value>)>{
    let (token,port)=credentials()?;
    let body=serde_json::to_string(request).ok().filter(|b|b.len()<=16384)?;
    let address=SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST,port));
    let mut stream=TcpStream::connect_timeout(&address,IO_TIMEOUT).ok()?;
    stream.set_write_timeout(Some(IO_TIMEOUT)).ok()?;stream.set_read_timeout(Some(APPROVAL_WAIT)).ok()?;
    let header=format!("POST /v1/approvals HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len());
    stream.write_all(header.as_bytes()).ok()?;stream.write_all(body.as_bytes()).ok()?;
    let mut response=Vec::new();
    stream.take(16384).read_to_end(&mut response).ok()?;
    let text=std::str::from_utf8(&response).ok()?;
    let (head,payload)=text.split_once("\r\n\r\n")?;
    if head.split_whitespace().nth(1)!=Some("200"){return None;}
    let value:serde_json::Value=serde_json::from_str(payload.trim()).ok()?;
    let behavior=value.get("behavior")?.as_str().filter(|b|matches!(*b,"allow"|"deny"|"deny_timeout"))?.to_string();
    Some((behavior,value.get("answers").cloned()))
}
fn publish(event:&Observation,now:i64){
    let Some((token,port))=credentials()else{return};
    let Ok(body)=serde_json::to_string(event)else{return;};if body.len()>4096{return;}
    if matches!(deliver(&body,&token,port),Delivery::Retryable)&&std::env::var("PYGG_SYNC_HOOK_SPOOL").as_deref()==Ok("1"){
        if let Ok(path)=pygg_sync_spool::path(){
            if let Ok(mut spool)=Spool::open(&path,&token,Duration::from_millis(30)){let _=spool.enqueue(&body,now);}
        }
    }
}
/// `pygg-sync-hook statusline [--print]`: forward Claude Code's rate limits to the local agent
/// (only when they changed or once a minute) and, with --print, print a short usage line.
/// Always exits 0; never blocks the status line.
fn statusline(print:bool){
    let mut bytes=Vec::new();
    if io::stdin().lock().take(64*1024).read_to_end(&mut bytes).is_err(){return;}
    let Some(input)=pygg_sync_hook::parse_input(&bytes)else{return};
    if print{let _=io::stdout().write_all(statusline_text(&input).as_bytes());}
    let Ok(now)=SystemTime::now().duration_since(UNIX_EPOCH).map(|d|d.as_millis() as i64)else{return};
    let Some(quota)=claude_quota(&input,now)else{return};
    // Throttle: same numbers within 60 s are not sent again.
    let signature=quota["windows"].to_string();
    let stamp=dirs_stamp();
    if let Some(path)=&stamp{
        if let Ok(old)=std::fs::read_to_string(path){
            if let Some((at,sig))=old.split_once('\n'){if sig==signature&&at.parse::<i64>().is_ok_and(|t|now-t<60_000){return;}}
        }
    }
    let Some((token,port))=credentials()else{return};
    let Ok(body)=serde_json::to_string(&quota)else{return};
    if let Ok(mut stream)=TcpStream::connect_timeout(&SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST,port)),IO_TIMEOUT){
        let _=stream.set_write_timeout(Some(IO_TIMEOUT));let _=stream.set_read_timeout(Some(IO_TIMEOUT));
        let header=format!("POST /v1/usage HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",body.len());
        if stream.write_all(header.as_bytes()).is_ok()&&stream.write_all(body.as_bytes()).is_ok(){
            let mut buf=[0u8;64];let _=stream.read(&mut buf);
            if let Some(path)=&stamp{let _=std::fs::write(path,format!("{now}\n{signature}"));}
        }
    }
}
fn dirs_stamp()->Option<std::path::PathBuf>{
    let home=std::env::var_os(if cfg!(windows){"USERPROFILE"}else{"HOME"})?;
    let dir=std::path::PathBuf::from(home).join(".pygg-sync");
    dir.is_dir().then(||dir.join("statusline-last.txt"))
}
fn main(){
    let args:Vec<String>=std::env::args().skip(1).collect();
    if args.first().map(String::as_str)==Some("statusline"){statusline(args.iter().any(|a|a=="--print"));return;}
    if args.first().map(String::as_str)==Some("mcp-ask"){mcp_ask();return;}
    let provider=args.first().map(String::as_str).unwrap_or("");
    let host=args.get(1).map(String::as_str).unwrap_or("");
    let event=args.get(2).map(String::as_str);
    if (2..=3).contains(&args.len()){
        let mut bytes=Vec::new();
        if io::stdin().lock().take(MAX_INPUT+1).read_to_end(&mut bytes).is_ok()&&bytes.len() as u64<=MAX_INPUT{
            if let (Some(raw),Ok(duration))=(pygg_sync_hook::parse_input(&bytes),SystemTime::now().duration_since(UNIX_EPOCH)){
                let now=duration.as_millis() as i64;
                if let Some(request)=permission_request(provider,host,&raw,now){
                    // Remote approval: print the phone's decision, or `{}` for the normal dialog.
                    let output=request_approval(&request)
                        .and_then(|(b,answers)|decision_output_for(provider,&b,answers.as_ref(),raw.get("tool_input")))
                        .unwrap_or_else(||no_decision_output(provider).into());
                    let _=io::stdout().write_all(output.as_bytes());
                    return;
                }
                if let Some(obs)=normalize(provider,host,event,&raw,now){publish(&obs,now);}
            }
        }
    }
    let _=io::stdout().write_all(neutral_output(provider,event).as_bytes());
}

// ---- Questions to the phone for runs started from the phone (MCP over stdio) ----------------
// Headless Claude Code has no AskUserQuestion, so the agent gives phone runs this one tool:
// `ask_user` sends one to four multiple-choice questions to the phone through the local agent
// (the same path as AskUserQuestion prompts) and returns the answers. The session id comes from
// the agent in PYGG_SYNC_ASK_SESSION; without it, or without an answer, the tool says so.
fn ask_tool()->serde_json::Value{
    let option=serde_json::json!({"type":"object","properties":{"label":{"type":"string","description":"Short choice, no commas (max 60 characters)"},"description":{"type":"string"}},"required":["label"]});
    let question=serde_json::json!({"type":"object","properties":{"question":{"type":"string"},"header":{"type":"string","description":"Short tag (max 40 characters)"},"multiSelect":{"type":"boolean"},"options":{"type":"array","items":option,"minItems":2,"maxItems":6}},"required":["question","options"]});
    serde_json::json!({"name":"ask_user","description":"Ask the user, who is away from the PC, one to four multiple-choice questions on their phone and wait for the answer (up to 5 minutes). Use this whenever you need the user to choose or confirm something.","inputSchema":{"type":"object","properties":{"questions":{"type":"array","items":question,"minItems":1,"maxItems":4}},"required":["questions"]}})
}
fn ask_phone(arguments:&serde_json::Value)->(bool,String){
    let Some(session)=std::env::var("PYGG_SYNC_ASK_SESSION").ok().filter(|s|!s.is_empty()&&s.len()<=128)else{return (true,"Questions cannot reach the phone for this session.".into())};
    let mut input=arguments.clone();
    if let Some(qs)=input.get_mut("questions").and_then(|q|q.as_array_mut()){
        for q in qs{if q.get("multiSelect").is_none(){q["multiSelect"]=serde_json::json!(false);}if q.get("header").is_none(){q["header"]=serde_json::json!("");}}
    }
    if pygg_sync_hook::questions_for_phone(&input).is_none(){
        return (true,"Questions must be 1-4 questions with 2-6 options each; option labels up to 60 characters without commas, questions up to 200 characters, each question different.".into());
    }
    let now=SystemTime::now().duration_since(UNIX_EPOCH).map(|d|d.as_millis() as i64).unwrap_or(0);
    let raw=serde_json::json!({"hook_event_name":"PermissionRequest","session_id":session,"cwd":std::env::current_dir().ok().map(|p|p.to_string_lossy().into_owned()),"tool_name":"AskUserQuestion","tool_input":input});
    let Some(request)=permission_request("claude-code","terminal",&raw,now)else{return (true,"Questions cannot reach the phone right now.".into())};
    match request_approval(&request){
        Some((b,Some(answers))) if b=="allow"=>(false,format!("The user answered on their phone: {answers}")),
        Some((b,_)) if b=="deny"=>(false,"The user declined to answer. Do not ask again; continue with your best judgement or stop and explain.".into()),
        _=>(false,"No answer from the user's phone within 5 minutes. Continue with your best judgement or stop and explain what you need.".into()),
    }
}
fn mcp_ask(){
    let stdin=io::stdin();let mut out=io::stdout();
    let mut line=String::new();
    loop{
        line.clear();
        match io::BufRead::read_line(&mut stdin.lock(),&mut line){Ok(0)|Err(_)=>return,Ok(_)=>{}}
        if line.len()>MAX_INPUT as usize{continue;}
        let Ok(msg)=serde_json::from_str::<serde_json::Value>(line.trim())else{continue};
        let Some(id)=msg.get("id").cloned()else{continue}; // notifications need no answer
        let result=match msg["method"].as_str().unwrap_or(""){
            "initialize"=>Ok(serde_json::json!({"protocolVersion":msg["params"]["protocolVersion"].as_str().unwrap_or("2025-06-18"),"capabilities":{"tools":{}},"serverInfo":{"name":"pygg-sync","version":env!("CARGO_PKG_VERSION")}})),
            "ping"=>Ok(serde_json::json!({})),
            "tools/list"=>Ok(serde_json::json!({"tools":[ask_tool()]})),
            "tools/call" if msg["params"]["name"]=="ask_user"=>{
                let (error,text)=ask_phone(&msg["params"]["arguments"]);
                Ok(serde_json::json!({"content":[{"type":"text","text":text}],"isError":error}))
            }
            _=>Err(serde_json::json!({"code":-32601,"message":"method not found"})),
        };
        let reply=match result{Ok(r)=>serde_json::json!({"jsonrpc":"2.0","id":id,"result":r}),Err(e)=>serde_json::json!({"jsonrpc":"2.0","id":id,"error":e})};
        if writeln!(out,"{reply}").and_then(|_|out.flush()).is_err(){return}
    }
}
