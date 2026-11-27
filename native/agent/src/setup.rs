//! Native setup operations. No subprocess execution, no config mutation.
use anyhow::{Result,ensure,Context};
use serde::Serialize;
use serde_json::{json,Value,Map};
use std::{fs,io::Read,path::Path};
use crate::contract::sha;

#[derive(Serialize)]
struct Spec{
    provider:&'static str,hosts:&'static [&'static str],events:&'static [&'static str],
    initial:&'static [&'static str],docs:&'static str,stage:&'static str,control:&'static str,
}
const SPECS:&[Spec]=&[
    Spec{provider:"claude-code",hosts:&["terminal","vscode","vscode-insiders","cursor","windsurf","jetbrains","desktop"],events:&["SessionStart","UserPromptSubmit","PostToolUse","PostToolUseFailure","Notification","PermissionRequest","Stop","StopFailure","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","PermissionRequest","Stop","StopFailure","SessionEnd"],docs:"https://code.claude.com/docs/en/hooks",stage:"experimental",control:"remote-approval"},
    Spec{provider:"codex",hosts:&["terminal","vscode","vscode-insiders","cursor","windsurf","desktop"],events:&["SessionStart","UserPromptSubmit","PostToolUse","PermissionRequest","Stop","Interrupt","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","PermissionRequest","Stop","Interrupt","SessionEnd"],docs:"https://learn.chatgpt.com/docs/hooks",stage:"experimental",control:"remote-approval"},
    Spec{provider:"cursor",hosts:&["cursor"],events:&["sessionStart","beforeSubmitPrompt","postToolUse","postToolUseFailure","stop","sessionEnd","beforeShellExecution","beforeMCPExecution"],initial:&["sessionStart","beforeSubmitPrompt","postToolUse","stop","sessionEnd"],docs:"https://cursor.com/docs/hooks",stage:"experimental",control:"remote-approval-while-away"},
    Spec{provider:"gemini-cli",hosts:&["terminal"],events:&["SessionStart","BeforeAgent","AfterTool","AfterAgent","Notification","SessionEnd"],initial:&["SessionStart","BeforeAgent","AfterTool","AfterAgent","Notification","SessionEnd"],docs:"https://geminicli.com/docs/hooks/reference",stage:"experimental",control:"unsupported"},
    Spec{provider:"qwen-code",hosts:&["terminal"],events:&["SessionStart","UserPromptSubmit","PostToolUse","PostToolUseFailure","Notification","PermissionRequest","Stop","StopFailure","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","PermissionRequest","Stop","StopFailure","SessionEnd"],docs:"https://qwenlm.github.io/qwen-code-docs/en/users/features/hooks/",stage:"experimental",control:"remote-approval"},
    Spec{provider:"droid",hosts:&["terminal"],events:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","Stop","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","Stop","SessionEnd"],docs:"https://docs.factory.com/reference/hooks-reference",stage:"experimental",control:"unsupported"},
    Spec{provider:"kiro",hosts:&["kiro"],events:&["SessionStart","UserPromptSubmit","PostToolUse","PermissionRequest","Stop","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","PermissionRequest","Stop","SessionEnd"],docs:"https://kiro.dev/docs/hooks/",stage:"experimental",control:"remote-approval"},
    Spec{provider:"grok",hosts:&["terminal"],events:&["SessionStart","UserPromptSubmit","PostToolUse","Stop","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","Stop","SessionEnd"],docs:"https://docs.x.ai/docs/grok-build/hooks",stage:"experimental",control:"unsupported"},
    Spec{provider:"qoder",hosts:&["terminal"],events:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","Stop","SessionEnd"],initial:&["SessionStart","UserPromptSubmit","PostToolUse","Notification","Stop","SessionEnd"],docs:"https://docs.qoder.com/cli/hooks",stage:"experimental",control:"unsupported"},
    Spec{provider:"github-copilot",hosts:&["terminal","vscode","vscode-insiders","desktop"],events:&["sessionStart","userPromptSubmitted","postToolUse","postToolUseFailure","agentStop","sessionEnd","errorOccurred"],initial:&["sessionStart","userPromptSubmitted","agentStop"],docs:"https://docs.github.com/en/copilot/reference/hooks-reference",stage:"experimental",control:"unsupported"},
    Spec{provider:"windsurf",hosts:&["windsurf","jetbrains"],events:&["pre_user_prompt","post_read_code","post_write_code","post_run_command","post_mcp_tool_use","post_cascade_response"],initial:&["pre_user_prompt","post_cascade_response"],docs:"https://docs.windsurf.com/de/windsurf/cascade/hooks",stage:"experimental",control:"unsupported"},
    Spec{provider:"antigravity",hosts:&["antigravity","desktop","terminal"],events:&["SessionStart","PreInvocation","PostInvocation","PostToolUse","Stop"],initial:&["SessionStart","PreInvocation","Stop"],docs:"https://antigravity.google/docs/hooks",stage:"experimental",control:"unsupported"},
];
pub fn catalog()->Value{json!(SPECS)}
/// Strip Windows verbatim prefixes (`\\?\C:\` → `C:\`, `\\?\UNC\srv\` → `\\srv\`); shells cannot use them.
fn plain(path_text:&str)->String{
    if let Some(rest)=path_text.strip_prefix(r"\\?\UNC\"){format!(r"\\{rest}")}
    else if let Some(rest)=path_text.strip_prefix(r"\\?\"){rest.to_string()}
    else{path_text.to_string()}
}
pub fn quote(path:&Path,shell:&str)->Result<String>{
    let path_text=plain(path.to_str().context("non UTF-8 path")?);
    ensure!(Path::new(&path_text).is_absolute()&&!path_text.contains('?')&&!path_text.chars().any(|c|c.is_control()),"absolute trusted path required");
    match shell{
        // Git Bash on Windows accepts drive paths with forward slashes.
        "posix"=>{let p=if cfg!(windows){path_text.replace('\\',"/")}else{path_text};Ok(format!("'{}'",p.replace('\'',"'\\''")))}
        "powershell"=>Ok(format!("'{}'",path_text.replace('\'', "''"))),
        // No quoting at all (a Windows short path without spaces): the same text runs in cmd.exe and
        // PowerShell, for agents that do not document which shell runs hooks (Kiro).
        "bare"=>{ensure!(path_text.chars().all(|c|c.is_ascii_alphanumeric()||matches!(c,':'|'\\'|'/'|'.'|'_'|'-'|'~')),"path needs quoting");Ok(path_text)}
        // cmd.exe: double quotes; Windows paths cannot contain them.
        "cmd"=>{ensure!(!path_text.contains('"')&&!path_text.contains('%'),"unsupported path");Ok(format!("\"{path_text}\""))}
        _=>anyhow::bail!("unsupported shell"),
    }
}
/// Fail-open invocation: observer hooks must never block the agent. The hook binary always exits 0;
/// this wrapper also turns shell-level failures (missing/uninstalled binary, launch error) into exit 0,
/// because exit code 2 means "block" for Claude Code and similar providers.
fn invoke(quoted:&str,shell:&str,args:&str)->String{
    match shell{
        "powershell"=>format!("& {quoted} {args}; exit 0"),
        // cmd.exe has no `|| true` equivalent that is safe here; only exit code 2 blocks these agents
        // and the hook itself always exits 0 (a missing binary gives 9009, a warning).
        "cmd"|"bare"=>format!("{quoted} {args}"),
        _=>format!("{quoted} {args} || true"),
    }
}
/// Claude Code runs command hooks through bash (Git Bash on Windows), regardless of the user's terminal.
fn effective_shell<'a>(provider:&str,shell:&'a str)->&'a str{if provider=="claude-code"{"posix"}else{shell}}
pub fn plan(provider:&str,host:&str,shell:&str,hook:&Path,all:bool)->Result<Value>{
    let spec=SPECS.iter().find(|s|s.provider==provider&&s.hosts.contains(&host)).context("unsupported connector")?;
    plan_events(provider,host,shell,hook,if all{spec.events}else{spec.initial})
}
/// Plan for an explicit event list (e.g. Cursor's approval hooks, present only while Away is on).
pub fn plan_events(provider:&str,host:&str,shell:&str,hook:&Path,events:&[&str])->Result<Value>{
    let spec=SPECS.iter().find(|s|s.provider==provider&&s.hosts.contains(&host)).context("unsupported connector")?;
    ensure!(events.iter().all(|e|spec.events.contains(e)),"unsupported event");
    ensure!(pygg_sync_hook::supported(provider,host),"unsupported connector");
    ensure!(matches!(shell,"posix"|"powershell")||(shell=="cmd"&&provider=="droid")||(shell=="bare"&&matches!(provider,"kiro"|"grok"|"qoder"|"kimi")),"unsupported shell");
    let shell=effective_shell(provider,shell);
    let quoted=quote(hook,shell)?;
    let command=invoke(&quoted,shell,&format!("{provider} {host}"));
    let with_event=|event:&str|invoke(&quoted,shell,&format!("{provider} {host} {event}"));
    let mut hooks=Map::new();
    for &event in events{
        let entries=match provider{
            // Approval hooks may wait for the phone (≤305 s); a crash must not let the command run.
            "cursor" if event.starts_with("before")&&event!="beforeSubmitPrompt"=>json!([{"command":command,"timeout":330,"failClosed":true}]),
            "cursor"=>json!([{"command":command}]),
            "windsurf"=>json!([{"command":command,"show_output":false}]),
            "github-copilot"=>json!([{"type":"command","command":with_event(event),"timeoutSec":3}]),
            // Gemini CLI: timeout in ms; tool events take a matcher.
            "gemini-cli"=>{
                let handler=json!({"name":"pygg-sync","type":"command","command":command,"timeout":5000});
                if event=="AfterTool"{json!([{"matcher":"*","hooks":[handler]}])}else{json!([{"hooks":[handler]}])}
            }
            // Qwen Code: Claude's shape; the shell is named so Windows does not depend on Git Bash.
            "qwen-code"=>{
                let mut handler=json!({"type":"command","command":command,"timeout":if event=="PermissionRequest"{330}else{5}});
                if shell=="powershell"{handler["shell"]=json!("powershell");}
                json!([{"hooks":[handler]}])
            }
            "droid"|"grok"|"qoder"=>json!([{"hooks":[{"type":"command","command":command,"timeout":5}]}]),
            "antigravity"=>{
                let handler=json!({"type":"command","command":with_event(event),"timeout":3});
                if event=="PostToolUse"{json!([{"matcher":"*","hooks":[handler]}])}else{json!([handler])}
            }
            // PermissionRequest may wait for the phone (approvals::TTL_MS = 300 s) while the user is away;
            // every other event is fire-and-forget.
            _=>json!([{"hooks":[{"type":"command","command":command,"timeout":if event=="PermissionRequest"{330}else{3}}]}]),
        };
        hooks.insert(event.into(),entries);
    }
    // Kiro: one file of our own in ~/.kiro/hooks, a list of named hooks.
    if provider=="kiro"{
        let list:Vec<Value>=events.iter().map(|&event|{
            let mut h=json!({"name":format!("pygg-sync-{event}"),"trigger":event,"action":{"type":"command","command":with_event(event)},"timeout":if event=="PermissionRequest"{330}else{5},"enabled":true});
            if matches!(event,"PostToolUse"|"PermissionRequest"){h["matcher"]=json!("*");}
            h
        }).collect();
        return Ok(json!({"provider":provider,"host":host,"shell":shell,"runtime":"rust","stage":"manual_preview","docs":spec.docs,"config":{"version":"v1","hooks":list}}));
    }
    let config=match provider{
        "antigravity"=>json!({"pygg-sync-observer":hooks}),
        "cursor"|"github-copilot"=>json!({"version":1,"hooks":hooks}),
        _=>json!({"hooks":hooks}),
    };
    Ok(json!({"provider":provider,"host":host,"shell":shell,"runtime":"rust","stage":"manual_preview","docs":spec.docs,"config":config}))
}
fn tree(value:&Value,depth:usize)->Result<()>{
    ensure!(depth<=32,"configuration too deep");
    match value{
        Value::Object(map)=>for (key,v) in map{
            ensure!(!matches!(key.as_str(),"__proto__"|"constructor"|"prototype"),"unsafe key");tree(v,depth+1)?;
        },
        Value::Array(items)=>for item in items{tree(item,depth+1)?;},
        _=>{}
    }Ok(())
}
fn commands<'a>(entry:&'a Value,out:&mut Vec<&'a str>){
    if let Some(command)=entry.get("command").and_then(Value::as_str){out.push(command);}
    else if let Some(children)=entry.get("hooks").and_then(Value::as_array){for child in children{commands(child,out);}}
}
// Review in memory; output intentionally excludes existing or merged configuration.
pub fn review(text:&str,plan:&Value,action:&str)->Result<Value>{
    ensure!(text.len()<=1024*1024&&matches!(action,"install"|"remove"),"invalid review");
    let original:Value=serde_json::from_str(text.trim_start_matches('\u{feff}'))?;
    tree(&original,0)?;
    let original=original.as_object().context("expected JSON object")?;
    let config=plan.get("config").and_then(Value::as_object).context("invalid plan")?;
    let mut changes=vec![];
    let add=action=="install";
    if plan["provider"]=="antigravity"{
        let name="pygg-sync-observer";
        let expected=config.get(name).context("missing definition")?;
        match original.get(name){
            None if add=>changes.push(json!({"event":name,"action":"add"})),
            Some(existing)=>{ensure!(existing==expected,"named hook conflict");if !add{changes.push(json!({"event":name,"action":"remove"}));}},
            _=>{}
        }
    }else{
        if let Some(expected)=config.get("version"){
            if let Some(version)=original.get("version"){ensure!(version==expected,"unsupported config version");}
            else if add{changes.push(json!({"event":"version","action":"add"}));}
        }
        let current=original.get("hooks").map(|v|v.as_object().context("unsupported hooks shape")).transpose()?;
        let expected=config.get("hooks").and_then(Value::as_object).context("invalid plan")?;
        for (event,entries) in expected{
            let entries=entries.as_array().context("invalid entries")?;
            let empty=vec![];
            let existing=current.and_then(|map|map.get(event)).map(|v|v.as_array().context("unsupported event shape")).transpose()?.unwrap_or(&empty);
            let count=if add{
                let mut n=0;
                for entry in entries{
                    if existing.contains(entry){continue;}
                    let mut desired=vec![];commands(entry,&mut desired);
                    let mut actual=vec![];for item in existing{commands(item,&mut actual);}
                    ensure!(!desired.iter().any(|c|actual.contains(c)),"existing command conflict");
                    n+=1;
                }n
            }else{existing.iter().filter(|item|entries.contains(item)).count()};
            if count>0{changes.push(json!({"event":event,"action":if add{"add"}else{"remove"},"count":count}));}
        }
    }
    Ok(json!({"action":action,"changed":!changes.is_empty(),"changes":changes,"originalDigest":sha(text.as_bytes()),"notes":["Read-only review. No settings changed."]}))
}
pub fn review_file(path:&Path,plan:&Value,action:&str)->Result<Value>{
    ensure!(path.is_absolute(),"absolute path required");
    let metadata=fs::symlink_metadata(path)?;
    ensure!(metadata.is_file()&&!metadata.file_type().is_symlink()&&metadata.len()<=1024*1024,"unsupported config file");
    let file=fs::File::open(path)?;
    let opened=file.metadata()?;
    ensure!(opened.is_file()&&opened.len()<=1024*1024,"configuration changed");
    #[cfg(unix)]{
        use std::os::unix::fs::MetadataExt;
        ensure!(opened.dev()==metadata.dev()&&opened.ino()==metadata.ino(),"configuration changed");
    }
    let mut text=String::new();file.take(1024*1024+1).read_to_string(&mut text)?;
    review(&text,plan,action)
}
