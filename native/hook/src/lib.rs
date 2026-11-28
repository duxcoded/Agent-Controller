use serde::Serialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use uuid::Uuid;

#[derive(Debug, Serialize)]
#[serde(rename_all="camelCase")]
pub struct Observation {
    version: u8,
    event_id: UuidString,
    provider: String,
    host: String,
    native_session_hash: String,
    kind: &'static str,
    observed_at: i64,
    #[serde(skip_serializing_if="Option::is_none")]
    native_turn_hash: Option<String>,
    /// Last path segment of the working directory only (never the full path).
    #[serde(skip_serializing_if="Option::is_none")]
    project: Option<String>,
    /// Tool name of the latest tool activity (never its arguments or output).
    #[serde(skip_serializing_if="Option::is_none")]
    activity: Option<String>,
    /// Full working directory, for the LOCAL agent only (git status of the project, FR-08).
    /// The agent keeps it on this PC and never sends it to the relay.
    #[serde(skip_serializing_if="Option::is_none")]
    workdir: Option<String>,
    /// Summary of a test/build command the agent ran (counts only, never output).
    #[serde(skip_serializing_if="Option::is_none")]
    check: Option<Check>,
    /// Claude Code's own session id and transcript file, for the LOCAL agent only (continue the
    /// session with `--resume`, read the chat on request). Never sent to the relay.
    #[serde(skip_serializing_if="Option::is_none")]
    session_id: Option<String>,
    #[serde(skip_serializing_if="Option::is_none")]
    transcript_path: Option<String>,
    /// Start of the agent's last reply (Stop hook `last_assistant_message`, Claude Code and Codex), redacted, ≤300 chars.
    #[serde(skip_serializing_if="Option::is_none")]
    last_reply: Option<String>,
}
#[derive(Debug,Serialize,Clone,PartialEq,Eq)]
#[serde(rename_all="camelCase")]
pub struct Check{pub kind:&'static str,pub tool:&'static str,#[serde(skip_serializing_if="Option::is_none")]pub passed:Option<u32>,#[serde(skip_serializing_if="Option::is_none")]pub failed:Option<u32>,pub ok:bool}

/// Which known test/build command a shell command is, if any: (kind, tool).
pub fn check_command(command:&str)->Option<(&'static str,&'static str)>{
    let c=command.to_ascii_lowercase();
    let words:Vec<&str>=c.split(|ch:char|ch.is_whitespace()||ch==';'||ch=='&'||ch=='|').filter(|w|!w.is_empty()).collect();
    let has=|a:&str,b:&str|words.windows(2).any(|w|w[0].ends_with(a)&&w[1]==b);
    let run=|tool:&str,what:&str|has(tool,what)||words.windows(3).any(|w|w[0].ends_with(tool)&&w[1]=="run"&&w[2].starts_with(what));
    for t in ["npm","pnpm","yarn","bun"]{
        if run(t,"test"){return Some(("test",if t=="npm"{"npm"}else{"node"}));}
        if run(t,"build"){return Some(("build",if t=="npm"{"npm"}else{"node"}));}
    }
    if has("node","--test")||words.iter().any(|w|*w=="jest"||*w=="vitest"||w.ends_with("/jest")||w.ends_with("/vitest")){return Some(("test","node"));}
    if has("cargo","test")||has("cargo","nextest"){return Some(("test","cargo"));}
    if has("cargo","build")||has("cargo","check")||has("cargo","clippy"){return Some(("build","cargo"));}
    if words.iter().any(|w|w.ends_with("pytest")||*w=="unittest"){return Some(("test","pytest"));}
    if has("go","test"){return Some(("test","go"));}
    if has("go","build")||has("go","vet"){return Some(("build","go"));}
    if has("flutter","test"){return Some(("test","flutter"));}
    if has("flutter","analyze")||has("flutter","build"){return Some(("build","flutter"));}
    if has("dotnet","test"){return Some(("test","dotnet"));}
    if has("dotnet","build"){return Some(("build","dotnet"));}
    if words.iter().any(|w|w.ends_with("mvn")||w.ends_with("gradle")||w.ends_with("gradlew")){
        return Some((if words.iter().any(|w|*w=="test"){"test"}else{"build"},"jvm"));
    }
    if words.iter().any(|w|w.ends_with("tsc")){return Some(("build","tsc"));}
    None
}
/// First number right before `label` in `text` (e.g. "57 passed").
fn count_before(text:&str,label:&str)->Option<u32>{
    let mut best=None;
    for (i,_) in text.match_indices(label){
        let head=text[..i].trim_end();
        let digits:String=head.chars().rev().take_while(char::is_ascii_digit).collect::<Vec<_>>().into_iter().rev().collect();
        if let Ok(n)=digits.parse::<u32>(){best=Some(best.unwrap_or(0)+n);}
    }
    best
}
/// Number right after `label` (e.g. "ℹ pass 57").
fn count_after(text:&str,label:&str)->Option<u32>{
    text.match_indices(label).filter_map(|(i,_)|text[i+label.len()..].trim_start().chars().take_while(char::is_ascii_digit).collect::<String>().parse::<u32>().ok()).last()
}
/// Summarise a known test/build command from its output: counts and pass/fail, never the output.
pub fn test_check(command:&str,output:&str,interrupted:bool)->Option<Check>{
    let (kind,tool)=check_command(command)?;
    let o=output;
    let (mut passed,mut failed)=(None,None);
    match tool{
        "cargo"=>{passed=count_before(o," passed;");failed=count_before(o," failed;");}
        "node"|"npm"=>{
            passed=count_after(o,"ℹ pass").or_else(||count_before(o," passed"));
            failed=count_after(o,"ℹ fail").or_else(||count_before(o," failed"));
        }
        "flutter"=>{
            if let Some(line)=o.lines().rev().find(|l|l.contains(": All tests passed!")||l.contains(": Some tests failed")){
                passed=line.split('+').nth(1).map(|s|s.chars().take_while(char::is_ascii_digit).collect::<String>()).and_then(|s|s.parse().ok());
                failed=line.split(" -").nth(1).map(|s|s.chars().take_while(char::is_ascii_digit).collect::<String>()).and_then(|s|s.parse().ok()).or(Some(0));
            }
        }
        _=>{passed=count_before(o," passed");failed=count_before(o," failed");}
    }
    let lower=o.to_ascii_lowercase();
    let error_words=["error[","error:","failed","fail:","panicked","exception","build failed","--- fail","not ok "];
    let ok=!interrupted&&match failed{Some(f)=>f==0&&!lower.contains("error["),None=>!error_words.iter().any(|w|lower.contains(w))};
    Some(Check{kind,tool,passed,failed,ok})
}
/// Command text and combined output of a finished shell tool, from the hook input.
fn shell_result(raw:&Value)->Option<(String,String,bool)>{
    let input=raw.get("tool_input")?;
    let command=match input.get("command"){
        Some(Value::String(s))=>s.clone(),
        Some(Value::Array(a))=>a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
        _=>return None,
    };
    let response=raw.get("tool_response");
    let output=match response{
        Some(Value::String(s))=>s.clone(),
        Some(v)=>[v.get("stdout"),v.get("stderr"),v.get("output")].into_iter().flatten().filter_map(Value::as_str).collect::<Vec<_>>().join("\n"),
        None=>String::new(),
    };
    let interrupted=response.and_then(|v|v.get("interrupted")).and_then(Value::as_bool).unwrap_or(false);
    Some((command,output,interrupted))
}
type UuidString = String;
fn text<'a>(v:&'a Value,key:&str)->Option<&'a str>{v.get(key)?.as_str()}
fn id<'a>(v:&'a Value,key:&str)->Option<&'a str>{
    text(v,key).filter(|s|!s.trim().is_empty()&&s.encode_utf16().count()<=1024)
}
fn present(v:&Value,key:&str)->bool{
    match v.get(key){
        None|Some(Value::Null)=>false,
        Some(Value::Bool(b))=>*b,
        Some(Value::String(s))=>!s.is_empty(),
        Some(Value::Number(n))=>n.as_f64().unwrap_or(0.0)!=0.0,
        _=>true,
    }
}
fn hash(s:&str)->String{format!("{:x}",Sha256::digest(s.as_bytes()))}
/// Folder name only: the last segment of a path, at most 64 UTF-16 units, no control characters.
pub fn project_name(path:&str)->Option<String>{
    let last=path.trim().trim_end_matches(['/','\\']).rsplit(['/','\\']).next()?.trim();
    if last.is_empty()||last.ends_with(':')||last.chars().any(char::is_control){return None;}
    let mut out=String::new();
    for c in last.chars(){if out.encode_utf16().count()+c.len_utf16()>64{break;}out.push(c);}
    Some(out)
}
/// The nearest folder at or above `path` that holds `.git` (a repository or worktree), else `path`.
/// At most 16 levels; only file-system existence checks.
pub fn repo_root(path:&str)->String{
    let start=std::path::Path::new(path.trim());
    for dir in start.ancestors().take(16){
        if dir.as_os_str().is_empty(){break;}
        if dir.join(".git").exists(){return dir.to_string_lossy().into_owned();}
    }
    path.to_string()
}
/// For a linked git worktree (`.git` is a file `gitdir: <main>/.git/worktrees/<name>`), the main
/// checkout, so its sessions carry the project's name rather than the worktree folder's
/// (e.g. `.claude/worktrees/trusting-elbakyan-e6e16c`). Anything else, submodules included, is returned as is.
pub fn main_checkout(root:&str)->String{
    let dir=std::path::Path::new(root);
    let marker=dir.join(".git");
    if !marker.is_file(){return root.to_string();}
    let Ok(meta)=std::fs::metadata(&marker) else{return root.to_string()};
    if meta.len()>4096{return root.to_string();}
    let Ok(text)=std::fs::read_to_string(&marker) else{return root.to_string()};
    let Some(gitdir)=text.lines().next().and_then(|l|l.strip_prefix("gitdir:")).map(str::trim).filter(|g|!g.is_empty()) else{return root.to_string()};
    let gitdir=std::path::Path::new(gitdir);
    let gitdir=if gitdir.is_absolute(){gitdir.to_path_buf()}else{dir.join(gitdir)};
    // <main>/.git/worktrees/<name>: two levels up is <main>/.git, whose parent is the main checkout.
    let worktrees=gitdir.parent();
    let dot_git=worktrees.and_then(|w|w.parent());
    let is_worktree=worktrees.and_then(|w|w.file_name()).is_some_and(|n|n=="worktrees")&&dot_git.and_then(|g|g.file_name()).is_some_and(|n|n==".git");
    match dot_git.and_then(|g|g.parent()).filter(|_|is_worktree){
        Some(main) if !main.as_os_str().is_empty()=>main.to_string_lossy().into_owned(),
        _=>root.to_string(),
    }
}
/// Tool identifier only: `mcp__server__tool` becomes `mcp:server`; anything unexpected is dropped.
pub fn tool_name(name:&str)->Option<String>{
    let name=match name.strip_prefix("mcp__"){Some(rest)=>format!("mcp:{}",rest.split("__").next()?),None=>name.to_string()};
    (!name.is_empty()&&name.len()<=64&&name.bytes().all(|b|b.is_ascii_alphanumeric()||matches!(b,b'_'|b'-'|b'.'|b':'))).then_some(name)
}
/// Claude Code waiting notifications: permission prompts and idle input prompts.
fn claude_wait(raw:&Value)->Option<&'static str>{
    let kind=text(raw,"notification_type").unwrap_or("");
    let message=text(raw,"message").unwrap_or("").to_ascii_lowercase();
    if kind=="permission_prompt"||message.contains("needs your permission"){Some("approval_requested")}
    else if kind=="idle_prompt"||message.contains("waiting for your input"){Some("input_requested")}
    else{None}
}
/// Cursor reports Windows folders as URI paths ("/f:/work/app"); make them real paths ("f:\work\app").
/// Hook input as JSON. Cursor on Windows pipes the event through Windows PowerShell with
/// `$OutputEncoding = UTF8`, which puts byte-order marks (two, in practice) in front of it; skip them.
pub fn parse_input(mut bytes:&[u8])->Option<Value>{
    while let Some(rest)=bytes.strip_prefix(b"\xEF\xBB\xBF"){bytes=rest;}
    serde_json::from_slice(bytes).ok()
}
pub fn cursor_root(root:&str)->String{
    let b=root.as_bytes();
    if b.len()>=3&&b[0]==b'/'&&b[1].is_ascii_alphabetic()&&b[2]==b':'&&(b.len()==3||b[3]==b'/'){
        let rest=&root[1..];
        let rest=if rest.len()==2{format!("{rest}/")}else{rest.to_string()};
        return if cfg!(windows){rest.replace('/',"\\")}else{rest};
    }
    root.to_string()
}
pub fn supported(provider:&str,host:&str)->bool{
    match provider{
        "claude-code"=>matches!(host,"terminal"|"vscode"|"vscode-insiders"|"cursor"|"windsurf"|"jetbrains"|"desktop"),
        "codex"=>matches!(host,"terminal"|"vscode"|"vscode-insiders"|"cursor"|"windsurf"|"desktop"),
        "cursor"=>host=="cursor",
        "gemini-cli"|"qwen-code"|"droid"|"grok"|"qoder"|"kimi"|"opencode"|"kilo-code"|"pi"=>host=="terminal",
        "kiro"=>matches!(host,"kiro"|"terminal"),
        "github-copilot"=>matches!(host,"terminal"|"vscode"|"vscode-insiders"|"desktop"),
        "windsurf"=>matches!(host,"windsurf"|"jetbrains"),
        "antigravity"=>matches!(host,"antigravity"|"desktop"|"terminal"),
        _=>false,
    }
}
pub fn normalize(provider:&str,host:&str,event:Option<&str>,raw:&Value,now:i64)->Option<Observation>{
    if !supported(provider,host)||!raw.is_object()||now<0{return None;}
    let mut turn=None;
    let mut observed_at=now;
    let (session,kind)=match provider{
        "claude-code"|"codex"=>{
            if present(raw,"agent_id")||present(raw,"agent_type"){return None;}
            // Cursor also runs ~/.claude/settings.json hooks ("third-party hooks"); its own hooks
            // already report the session, so these copies are dropped.
            if provider=="claude-code"&&present(raw,"cursor_version"){return None;}
            let kind=match text(raw,"hook_event_name")?{
                "SessionStart"=>"session_discovered",
                "UserPromptSubmit"=>"turn_started",
                "PostToolUse"=>"tool_activity",
                "PostToolUseFailure" if provider=="claude-code"=>"tool_activity",
                "Notification" if provider=="claude-code"=>claude_wait(raw)?,
                "Stop"=>"turn_ended",
                "StopFailure" if provider=="claude-code"=>"failed",
                "Interrupt" if provider=="codex"=>"interrupted",
                "SessionEnd"=>"source_disconnected",
                _=>return None,
            };
            (id(raw,"session_id")?,kind)
        }
        // Claude-style hooks (docs: qwenlm.github.io/qwen-code-docs, docs.factory.com/reference/hooks-reference,
        // kiro.dev/docs/hooks, geminicli.com/docs/hooks, docs.qoder.com/cli/hooks) and our own plugins
        // for opencode, Kilo and Pi, which send the same shape. Subagent events are ignored.
        "qwen-code"|"droid"|"kiro"|"gemini-cli"|"grok"|"qoder"|"kimi"|"opencode"|"kilo-code"|"pi"=>{
            if present(raw,"agent_id")||present(raw,"agent_type"){return None;}
            // Kiro does not document stdin for every trigger: the installed command names the event.
            let name=text(raw,"hook_event_name").or(event)?;
            // Agents differ in case and separators: SessionStart, sessionStart, session_start.
            let canon=name.replace('_',"").to_ascii_lowercase();
            let kind=match canon.as_str(){
                "sessionstart"|"agentspawn"=>"session_discovered",
                "userpromptsubmit"|"beforeagent"=>"turn_started",
                "posttooluse"|"aftertool"|"posttoolusefailure"=>"tool_activity",
                "stop"|"afteragent"=>"turn_ended",
                "stopfailure"=>"failed",
                "notification" if provider=="gemini-cli"=>if text(raw,"notification_type")==Some("ToolPermission"){"approval_requested"}else{return None},
                "notification"=>claude_wait(raw)?,
                "interrupt"=>"interrupted",
                "sessionend"=>"source_disconnected",
                _=>return None,
            };
            (id(raw,"session_id")?,kind)
        }
        "cursor"=>{
            if present(raw,"agent_id")||present(raw,"subagent_id"){return None;}
            let primary=present(raw,"conversation_id");
            if primary&&present(raw,"session_id")&&raw.get("conversation_id")!=raw.get("session_id"){return None;}
            let session=id(raw,if primary{"conversation_id"}else{"session_id"})?;
            let kind=match text(raw,"hook_event_name")?{
                "sessionStart"=>"session_discovered",
                "beforeSubmitPrompt"=>"turn_started",
                "postToolUse"|"postToolUseFailure"=>"tool_activity",
                "sessionEnd"=>"source_disconnected",
                "stop"=>match text(raw,"status")?{
                    "completed"=>"turn_ended","aborted"=>"interrupted","error"=>"failed",_=>return None
                },
                _=>return None,
            };
            (session,kind)
        }
        "github-copilot"=>{
            if raw.get("hook_event_name").is_some()||present(raw,"agentId")||present(raw,"agentType"){return None;}
            let kind=match event?{
                "sessionStart"=>"session_discovered",
                "userPromptSubmitted"=>"turn_started",
                "postToolUse"|"postToolUseFailure"=>"tool_activity",
                "agentStop" if text(raw,"stopReason")==Some("end_turn")=>"turn_ended",
                "sessionEnd"=>"source_disconnected",
                "errorOccurred" if raw.get("recoverable")==Some(&Value::Bool(false))&&text(raw,"errorContext")!=Some("tool_execution")=>"failed",
                _=>return None,
            };
            (id(raw,"sessionId")?,kind)
        }
        "windsurf"=>{
            turn=Some(hash(id(raw,"execution_id")?));
            observed_at=chrono::DateTime::parse_from_rfc3339(text(raw,"timestamp")?).ok()?.timestamp_millis();
            let kind=match text(raw,"agent_action_name")?{
                "pre_user_prompt"=>"turn_started",
                "post_read_code"|"post_write_code"|"post_run_command"|"post_mcp_tool_use"=>"tool_activity",
                "post_cascade_response"=>"turn_ended",
                _=>return None,
            };
            (id(raw,"trajectory_id")?,kind)
        }
        "antigravity"=>{
            let name=event?;
            if raw.get("hookEventName").is_some()&&text(raw,"hookEventName")!=Some(name){return None;}
            if present(raw,"agentId")||present(raw,"subagentId"){return None;}
            let kind=match name{
                "SessionStart"=>"session_discovered",
                "PreInvocation"|"PostInvocation"|"PostToolUse"=>"tool_activity",
                "Stop" if raw.get("fullyIdle")==Some(&Value::Bool(true))=>match text(raw,"terminationReason")?{
                    "model_stop"=>"turn_ended",
                    "error"|"max_steps_exceeded"=>"failed",
                    _=>return None,
                },
                _=>return None,
            };
            (id(raw,"conversationId")?,kind)
        }
        _=>return None,
    };
    if observed_at<0||observed_at>now.saturating_add(30000)||now.saturating_sub(observed_at)>=120000{return None;}
    let project=match provider{
        "cursor"=>raw.get("workspace_roots").and_then(Value::as_array).and_then(|a|a.first()).and_then(Value::as_str).map(|r|main_checkout(&repo_root(&cursor_root(r)))).as_deref().and_then(project_name),
        // The repository's folder, not a subfolder the agent happened to `cd` into ("src", "views").
        // A git worktree is named after its main checkout.
        _=>text(raw,"cwd").map(|c|main_checkout(&repo_root(c))).as_deref().and_then(project_name),
    };
    let activity=if kind=="tool_activity"{text(raw,"tool_name").and_then(tool_name)}else{None};
    let workdir=match provider{
        "cursor"=>raw.get("workspace_roots").and_then(Value::as_array).and_then(|a|a.first()).and_then(Value::as_str).map(cursor_root),
        _=>text(raw,"cwd").map(str::to_string),
    }.filter(|p|p.len()<=1024&&!p.chars().any(char::is_control));
    let check=if kind=="tool_activity"&&matches!(text(raw,"tool_name"),Some("Bash"|"PowerShell"|"shell"|"exec"|"run_shell_command"|"Execute"|"execute_bash"|"bash")){
        shell_result(raw).and_then(|(c,o,i)|test_check(&c,&o,i))
    }else{None};
    // Local only (never leaves the PC): what lets the phone continue a session and read its chat.
    let local=|k:&str|if matches!(provider,"claude-code"|"codex"){text(raw,k).filter(|v|!v.is_empty()&&v.len()<=1024&&!v.chars().any(char::is_control)).map(str::to_string)}else{None};
    let last_reply=if matches!(provider,"claude-code"|"codex")&&kind=="turn_ended"{text(raw,"last_assistant_message").map(|m|clamp_summary(&m.lines().map(redact).collect::<Vec<_>>().join(" "))).filter(|m|!m.is_empty())}else{None};
    Some(Observation{version:1,event_id:Uuid::new_v4().to_string(),provider:provider.into(),host:host.into(),native_session_hash:hash(session),kind,observed_at,native_turn_hash:turn,project,activity,workdir,check,
        session_id:local("session_id"),transcript_path:local("transcript_path"),last_reply})
}
pub fn neutral_output(provider:&str,event:Option<&str>)->&'static str{
    if provider=="antigravity"&&event==Some("Stop"){r#"{"decision":"stop"}"#}
    // Kiro adds hook stdout to the agent's context; Droid may too: print nothing.
    else if matches!(provider,"windsurf"|"kiro"|"droid"|"grok"|"qoder"|"kimi"|"opencode"|"kilo-code"|"pi"){""}
    else{"{}"}
}

// ---- Remote approvals (Claude Code PermissionRequest) -------------------------------------
// While the user is away, the hook forwards a permission prompt to the local agent and waits a
// bounded time for an answer from the paired phone. Only the tool name and a short, redacted
// summary of its input leave the hook. Any failure prints `{}`: Claude Code then shows its
// normal permission dialog (fail-open, docs/adr/0002-fail-open.md).
pub const MAX_SUMMARY:usize=300;
const MASK:&str="•••";

#[derive(Debug,Serialize)]
#[serde(rename_all="camelCase")]
pub struct ApprovalRequest{pub event:Observation,pub tool:String,pub summary:String,
    /// AskUserQuestion only: the questions and their options, within the relay limits.
    #[serde(skip_serializing_if="Option::is_none")]
    pub questions:Option<Value>}

/// Relay limits for AskUserQuestion (packages/protocol/src/approval.mjs QUESTION_LIMITS).
const Q_MAX:usize=4;const OPT_MAX:usize=6;const Q_LEN:usize=200;const HEADER_LEN:usize=40;const LABEL_LEN:usize=60;const DESC_LEN:usize=120;
fn fits(s:&str,max:usize,min:usize)->bool{let n=s.encode_utf16().count();n>=min&&n<=max&&!s.chars().any(char::is_control)}
/// The questions as the phone may show them, or None when anything is outside the limits.
/// Labels are never shortened: the answer must name the exact label Claude offered.
pub fn questions_for_phone(input:&Value)->Option<Value>{
    let qs=input.get("questions")?.as_array()?;
    if qs.is_empty()||qs.len()>Q_MAX{return None;}
    let mut seen=std::collections::HashSet::new();
    let mut out=Vec::new();
    for q in qs{
        let question=q.get("question")?.as_str()?;
        let header=q.get("header").and_then(Value::as_str).unwrap_or("");
        let multi=q.get("multiSelect").and_then(Value::as_bool).unwrap_or(false);
        if !fits(question,Q_LEN,1)||!seen.insert(question.to_string()){return None;}
        let opts=q.get("options")?.as_array()?;
        if opts.is_empty()||opts.len()>OPT_MAX{return None;}
        let mut labels=std::collections::HashSet::new();
        let mut options=Vec::new();
        for o in opts{
            let label=o.get("label")?.as_str()?;
            if !fits(label,LABEL_LEN,1)||label.contains(',')||!labels.insert(label.to_string()){return None;}
            let description=clamp_to(&redact(o.get("description").and_then(Value::as_str).unwrap_or("")),DESC_LEN);
            options.push(serde_json::json!({"label":label,"description":description}));
        }
        out.push(serde_json::json!({"question":redact_keep(question),"header":clamp_to(header,HEADER_LEN),"multiSelect":multi,"options":options}));
    }
    // A redacted question text would no longer match the answer key: refuse instead.
    if out.iter().zip(qs).any(|(o,q)|o["question"]!=q["question"]){return None;}
    Some(Value::Array(out))
}
fn redact_keep(s:&str)->String{redact(s)}
fn clamp_to(s:&str,max:usize)->String{
    let line:String=s.chars().map(|c|if c.is_control(){' '}else{c}).collect();
    let mut out=String::new();
    for c in line.chars(){if out.encode_utf16().count()+c.len_utf16()>max{break;}out.push(c);}
    out
}

fn secretish_key(k:&str)->bool{
    let k=k.trim_start_matches('-').to_ascii_lowercase();
    ["token","secret","password","passwd","pwd","apikey","api_key","api-key","auth","credential","private_key","access_key"].iter().any(|s|k.contains(s))
}
fn secretish_value(v:&str)->bool{
    // Long opaque strings (API keys, JWTs, hex digests), but not paths or URLs.
    let core=v.trim_matches(|c|matches!(c,'"'|'\''|','|';'|')'|'('));
    core.chars().count()>=24&&!core.contains('/')&&!core.contains('\\')
        &&core.chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,'_'|'-'|'+'|'='|'.'))
        &&core.chars().any(|c|c.is_ascii_digit())&&core.chars().any(|c|c.is_ascii_alphabetic())
}
/// Mask things that look like credentials. Conservative: masks too much rather than too little.
pub fn redact(text:&str)->String{
    let mut out:Vec<String>=Vec::new();
    let mut mask_next=false;
    for word in text.split(' '){
        if mask_next&&!word.is_empty(){out.push(MASK.into());mask_next=false;continue;}
        let lower=word.to_ascii_lowercase();
        if lower=="bearer"||lower=="-p"||lower.ends_with(":bearer"){out.push(word.into());mask_next=true;continue;}
        if let Some((k,_))=word.split_once('=').filter(|(k,v)|!v.is_empty()&&secretish_key(k)){out.push(format!("{k}={MASK}"));continue;}
        if secretish_key(&lower)&&lower.starts_with("--")&&!lower.contains('='){out.push(word.into());mask_next=true;continue;}
        // user:password@host in URLs
        if let Some(at)=word.find('@'){
            if let Some(scheme)=word.find("://"){
                if scheme+3<at&&word[scheme+3..at].contains(':'){out.push(format!("{}{MASK}{}",&word[..scheme+3],&word[at..]));continue;}
            }
        }
        if secretish_value(word){out.push(MASK.into());continue;}
        out.push(word.into());
    }
    out.join(" ")
}
/// One line, no control characters, at most MAX_SUMMARY UTF-16 units (the relay's limit).
pub fn clamp_summary(text:&str)->String{
    let line:String=text.chars().map(|c|if c.is_control(){' '}else{c}).collect();
    let line=line.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut out=String::new();
    for c in line.chars(){
        if out.encode_utf16().count()+c.len_utf16()>MAX_SUMMARY-1{out.push('…');break;}
        out.push(c);
    }
    out
}
/// What the phone shows: the command, file path or URL the tool wants to use.
pub fn tool_summary(tool:&str,input:&Value)->String{
    let field=|k:&str|input.get(k).and_then(Value::as_str);
    // Codex may pass the command as an argv array.
    let joined=input.get("command").and_then(Value::as_array).map(|a|a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "));
    let patch_files=||input.get("command").or_else(||input.get("patch")).or_else(||input.get("input")).and_then(Value::as_str).map(|p|{
        p.lines().filter_map(|l|["*** Update File: ","*** Add File: ","*** Delete File: "].iter().find_map(|k|l.strip_prefix(k))).collect::<Vec<_>>().join(", ")
    });
    if let Some(cmd)=joined.filter(|_|matches!(tool,"Bash"|"shell"|"exec")){return clamp_summary(&redact(&cmd));}
    if tool=="apply_patch"{return clamp_summary(&redact(&patch_files().unwrap_or_default()));}
    let raw=match tool{
        "Bash"|"PowerShell"|"shell"|"exec"|"Shell"=>field("command"),
        "Edit"|"MultiEdit"|"Write"|"Read"|"NotebookEdit"=>field("file_path").or_else(||field("notebook_path")),
        "WebFetch"=>field("url"),
        "WebSearch"=>field("query"),
        "Glob"|"Grep"=>field("pattern"),
        _=>None,
    }.unwrap_or("");
    clamp_summary(&redact(raw))
}
/// Build the request for a Claude Code `PermissionRequest` hook event, or None when it is not one.
pub fn permission_request(provider:&str,host:&str,raw:&Value,now:i64)->Option<ApprovalRequest>{
    if !supported(provider,host){return None;}
    let (session,tool,summary,questions,project)=match provider{
        // Claude Code and Codex share the PermissionRequest hook and its decision schema.
        // Qwen Code copies the PermissionRequest hook and its decision schema.
        "claude-code"|"codex"|"qwen-code"=>{
            if text(raw,"hook_event_name")!=Some("PermissionRequest"){return None;}
            if present(raw,"agent_id")||present(raw,"agent_type"){return None;}
            let tool_raw=text(raw,"tool_name")?;
            let summary=raw.get("tool_input").map(|i|tool_summary(tool_raw,i)).unwrap_or_default();
            // Questions the phone cannot show faithfully are answered on the PC.
            let questions=if provider=="claude-code"&&tool_raw=="AskUserQuestion"{Some(questions_for_phone(raw.get("tool_input")?)?)}else{None};
            (id(raw,"session_id")?,tool_name(tool_raw)?,summary,questions,text(raw,"cwd").and_then(project_name))
        }
        // Cursor: shell and MCP permission hooks (installed only while the user is Away).
        "cursor"=>{
            if present(raw,"agent_id")||present(raw,"subagent_id"){return None;}
            let session=id(raw,"conversation_id").or_else(||id(raw,"session_id"))?;
            let (tool,summary)=match text(raw,"hook_event_name")?{
                "beforeShellExecution"=>("Shell".to_string(),clamp_summary(&redact(text(raw,"command").unwrap_or("")))),
                "beforeMCPExecution"=>{
                    let server=text(raw,"mcp_server_name").unwrap_or("server");
                    (tool_name(&format!("mcp__{server}__x"))?,clamp_summary(&redact(text(raw,"tool_name").unwrap_or(""))))
                }
                _=>return None,
            };
            let project=raw.get("workspace_roots").and_then(Value::as_array).and_then(|a|a.first()).and_then(Value::as_str).and_then(project_name);
            (session,tool,summary,None,project)
        }
        // Kiro PermissionRequest (CLI 3.4+, IDE 1.4.236+): answered with hookSpecificOutput.decision.
        "kiro"=>{
            if !matches!(text(raw,"hook_event_name"),Some("PermissionRequest"|"permissionRequest")){return None;}
            if present(raw,"agent_id")||present(raw,"agent_type"){return None;}
            let tool_raw=text(raw,"tool_name")?;
            let input=raw.get("tool_input");
            let field=|k:&str|input.and_then(|i|i.get(k)).and_then(Value::as_str);
            let summary=clamp_summary(&redact(field("command").or_else(||field("path")).or_else(||field("file_path")).or_else(||field("url")).unwrap_or("")));
            (id(raw,"session_id")?,tool_name(tool_raw)?,summary,None,text(raw,"cwd").and_then(project_name))
        }
        _=>return None,
    };
    let event=Observation{version:1,event_id:Uuid::new_v4().to_string(),provider:provider.into(),host:host.into(),native_session_hash:hash(session),kind:"approval_requested",observed_at:now,native_turn_hash:None,project,activity:None,workdir:None,check:None,session_id:None,transcript_path:None,last_reply:None};
    Some(ApprovalRequest{event,tool,summary,questions})
}
/// What a provider's permission hook prints when the phone did not decide.
/// Claude Code / Codex: `{}` = normal dialog. Cursor: "ask" = Cursor asks on the PC.
pub fn no_decision_output(provider:&str)->&'static str{match provider{"cursor"=>r#"{"permission":"ask"}"#,"kiro"=>"",_=>"{}"}}
/// Provider-specific decision output.
pub fn decision_output_for(provider:&str,behavior:&str,answers:Option<&Value>,tool_input:Option<&Value>)->Option<String>{
    if provider=="cursor"{
        return match behavior{
            "allow"=>Some(serde_json::json!({"permission":"allow"}).to_string()),
            "deny"=>Some(serde_json::json!({"permission":"deny","user_message":"Denied from Pygg Sync on your phone.","agent_message":"The user denied this from their phone."}).to_string()),
            "deny_timeout"=>Some(serde_json::json!({"permission":"deny","user_message":"No answer from your phone within 5 minutes.","agent_message":"Not run: no answer from the user's phone within 5 minutes."}).to_string()),
            _=>None,
        };
    }
    decision_output_with(behavior,answers,tool_input)
}
/// Hook output for a phone decision. `deny` tells Claude why, so it can adjust instead of retrying.
pub fn decision_output(behavior:&str)->Option<String>{decision_output_with(behavior,None,None)}
/// With answers (AskUserQuestion): allow and echo the original input plus `answers`, as Claude
/// Code requires. The original input never left this PC; only the answers came back.
pub fn decision_output_with(behavior:&str,answers:Option<&Value>,tool_input:Option<&Value>)->Option<String>{
    let decision=match (behavior,answers){
        ("allow",Some(a))=>{
            let mut input=tool_input?.as_object()?.clone();
            let valid=a.as_object().is_some_and(|m|!m.is_empty()&&m.values().all(Value::is_string));
            if !valid{return None;}
            input.insert("answers".into(),a.clone());
            serde_json::json!({"behavior":"allow","updatedInput":Value::Object(input)})
        }
        ("allow",None)=>serde_json::json!({"behavior":"allow"}),
        ("deny",_)=>serde_json::json!({"behavior":"deny","message":"Denied from Pygg Sync on the user's phone."}),
        // A run started from the phone has no dialog on the PC, so an unanswered prompt is refused.
        ("deny_timeout",_)=>serde_json::json!({"behavior":"deny","message":"Not run: no answer from the user's phone within 5 minutes (Pygg Sync). Continue without it or stop and explain what you need."}),
        _=>return None,
    };
    Some(serde_json::json!({"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":decision}}).to_string())
}

// ---- Claude Code usage from the status line (FR-06) ---------------------------------------
/// Documented status line input `rate_limits` -> the agent's quota sample (provider claude-code).
/// `resetsAt` is Unix seconds; percentages are rounded. None when the input has no limits
/// (API-key users, or before the first API response).
pub fn claude_quota(input:&Value,now:i64)->Option<Value>{
    let limits=input.get("rate_limits")?;
    let mut windows=vec![];
    for (slot,minutes) in [("five_hour",300u32),("seven_day",10080)]{
        let Some(w)=limits.get(slot).filter(|v|v.is_object())else{continue};
        let Some(used)=w.get("used_percentage").and_then(Value::as_f64).filter(|v|v.is_finite()&&*v>=0.0)else{continue};
        let resets=w.get("resets_at").and_then(Value::as_f64).map(|v|v as i64).filter(|v|(0..=4_102_444_800).contains(v));
        windows.push(serde_json::json!({"slot":slot,"usedPercent":(used.round() as u64).min(1000),"windowMinutes":minutes,"resetsAt":resets}));
    }
    if windows.is_empty(){return None;}
    Some(serde_json::json!({"provider":"claude-code","observedAt":now,"ordinaryUsageAllowed":null,"windows":windows}))
}
/// Short status line text when the user had no status line of their own: "5h 34% · 7d 12%".
pub fn statusline_text(input:&Value)->String{
    let part=|slot:&str,label:&str|input["rate_limits"][slot]["used_percentage"].as_f64().filter(|v|v.is_finite()).map(|v|format!("{label} {}%",v.round() as i64));
    [part("five_hour","5h"),part("seven_day","7d")].into_iter().flatten().collect::<Vec<_>>().join(" · ")
}
