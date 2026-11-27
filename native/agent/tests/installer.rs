use pygg_sync_agent::{connect,installer,managed_hooks};
use serde_json::{json,Value};
use std::{fs,path::Path};

fn hook()->&'static Path{
    if cfg!(windows){Path::new(r"\\?\C:\Users\me\AppData\Local\Pygg Sync\runtime\pygg-sync-hook.exe")}else{Path::new("/opt/Pygg Sync/pygg-sync-hook")}
}
fn read(p:&Path)->Value{serde_json::from_slice(&fs::read(p).unwrap()).unwrap()}
fn commands(v:&Value)->Vec<String>{
    let mut out=vec![];
    fn walk(v:&Value,out:&mut Vec<String>){match v{
        Value::Object(m)=>{if let Some(c)=m.get("command").and_then(Value::as_str){out.push(c.into());}for x in m.values(){walk(x,out);}}
        Value::Array(a)=>for x in a{walk(x,out);},_=>{}
    }}
    walk(v,&mut out);out
}

#[test]
fn claude_install_replaces_legacy_hook_keeps_user_settings_and_survives_rewrite(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".claude")).unwrap();
    let path=home.path().join(".claude/settings.json");
    // Real broken entry from the first Windows install plus a user's own hook.
    let original=json!({"permissions":{"allow":["Bash(ls)"]},"autoUpdatesChannel":"latest","hooks":{
        "Stop":[{"hooks":[{"type":"command","command":"& '\\\\?\\C:\\Users\\me\\AppData\\Local\\Pygg Sync\\runtime\\pygg-sync-hook.exe' claude-code terminal","timeout":3}]},
                {"hooks":[{"type":"command","command":"notify-send done"}]}]}});
    fs::write(&path,serde_json::to_vec_pretty(&original).unwrap()).unwrap();
    let plan=installer::plan_for("claude-code",hook()).unwrap();
    assert_eq!(managed_hooks::semantic_state(home.path(),&plan).unwrap()["state"],"outdated");

    let r=managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).unwrap();
    assert_eq!(r["changed"],true);
    let v=read(&path);
    assert_eq!(v["permissions"],original["permissions"]);
    let cmds=commands(&v);
    assert!(cmds.contains(&"notify-send done".to_string()));
    assert!(cmds.iter().all(|c|!c.starts_with('&')&&!c.contains(r"\\?\")),"{cmds:?}");
    assert!(cmds.iter().filter(|c|managed_hooks::ours(c)).all(|c|c.ends_with("|| true")),"{cmds:?}");
    assert_eq!(managed_hooks::semantic_state(home.path(),&plan).unwrap()["state"],"installed");
    // Idempotent.
    assert_eq!(managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).unwrap()["changed"],false);

    // Claude Code rewrites the file with another key order: still recognised as installed.
    let mut reordered=serde_json::Map::new();
    for k in ["hooks","autoUpdatesChannel","permissions"]{reordered.insert(k.into(),v[k].clone());}
    fs::write(&path,serde_json::to_vec(&Value::Object(reordered)).unwrap()).unwrap();
    assert_eq!(managed_hooks::semantic_state(home.path(),&plan).unwrap()["state"],"installed");

    // Uninstall removes only our entries and every backup copy of user settings.
    let r=managed_hooks::ensure_removed(home.path(),state.path(),"claude-code").unwrap();
    assert_eq!(r["changed"],true);
    let v=read(&path);
    assert_eq!(v["permissions"],original["permissions"]);assert_eq!(v["autoUpdatesChannel"],"latest");
    assert_eq!(commands(&v),vec!["notify-send done".to_string()]);
    assert!(fs::read_dir(home.path().join(".claude")).unwrap().flatten().all(|e|!e.file_name().to_string_lossy().ends_with(".bak")));
    assert_eq!(managed_hooks::semantic_state(home.path(),&plan).unwrap()["state"],"not_installed");
    assert_eq!(managed_hooks::ensure_removed(home.path(),state.path(),"claude-code").unwrap()["changed"],false);
}

#[test]
fn cursor_config_created_when_directory_exists_and_hooks_removed_cleanly(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    let plan=installer::plan_for("cursor",hook()).unwrap();
    assert!(managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).is_err(),"no .cursor directory: must not create");
    fs::create_dir(home.path().join(".cursor")).unwrap();
    managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).unwrap();
    let path=home.path().join(".cursor/hooks.json");
    let v=read(&path);assert_eq!(v["version"],1);
    let suffix=if cfg!(windows){"; exit 0"}else{"|| true"};
    assert!(commands(&v).iter().all(|c|c.ends_with(suffix)),"{v}");
    managed_hooks::ensure_removed(home.path(),state.path(),"cursor").unwrap();
    assert_eq!(read(&path),json!({"version":1}));
}

#[test]
fn duplicate_keys_are_refused_not_rewritten(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".claude")).unwrap();
    let path=home.path().join(".claude/settings.json");
    fs::write(&path,br#"{"x":1,"x":2}"#).unwrap();
    let plan=installer::plan_for("claude-code",hook()).unwrap();
    assert!(managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).is_err());
    assert_eq!(fs::read(&path).unwrap(),br#"{"x":1,"x":2}"#);
}

fn b64url(bytes:&[u8])->String{
    const A:&[u8]=b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut s=String::new();
    for c in bytes.chunks(3){
        let n=(c[0] as u32)<<16|(*c.get(1).unwrap_or(&0) as u32)<<8|*c.get(2).unwrap_or(&0) as u32;
        for i in 0..=c.len(){s.push(A[(n>>(18-6*i)&63) as usize] as char);}
    }
    s
}
#[test]
fn connection_code_parsing(){
    let code="ab".repeat(32);
    let payload=json!({"version":1,"kind":"device","origin":"https://sync.example.com","code":code}).to_string();
    let parsed=connect::parse(&format!("  pygg-sync:1:{}\n",b64url(payload.as_bytes()))).unwrap();
    assert_eq!(parsed,connect::Code{origin:"https://sync.example.com".into(),code:code.clone()});
    assert_eq!(connect::parse(&payload).unwrap(),parsed,"QR JSON accepted too");
    for bad in [
        json!({"version":1,"kind":"viewer","origin":"https://sync.example.com","code":code}),
        json!({"version":1,"kind":"device","origin":"http://sync.example.com","code":code}),
        json!({"version":1,"kind":"device","origin":"https://sync.example.com","code":"short"}),
        json!({"version":2,"kind":"device","origin":"https://sync.example.com","code":code}),
        json!({"version":1,"kind":"device","origin":"https://sync.example.com","code":code,"extra":1}),
    ]{assert!(connect::parse(&bad.to_string()).is_err(),"{bad}");}
    assert!(connect::parse("pygg-sync:1:!!!").is_err());
    assert!(connect::parse("").is_err());
}

#[test]
fn codex_hooks_json_is_created_with_fail_open_commands_and_permission_request(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".codex")).unwrap();
    let plan=installer::plan_for("codex",hook()).unwrap();
    managed_hooks::ensure_installed(home.path(),state.path(),&plan,false).unwrap();
    let v=read(&home.path().join(".codex/hooks.json"));
    for e in ["SessionStart","UserPromptSubmit","PostToolUse","PermissionRequest","Stop","Interrupt","SessionEnd"]{assert!(v["hooks"][e].is_array(),"{e}");}
    assert_eq!(v["hooks"]["PermissionRequest"][0]["hooks"][0]["timeout"],330);
    for c in commands(&v){
        if cfg!(windows){assert!(c.starts_with("& '")&&c.ends_with("codex terminal; exit 0"),"{c}");}else{assert!(c.ends_with("codex terminal || true"),"{c}");}
    }
    assert!(v.get("version").is_none(),"Codex hooks.json has no version key");
    installer::uninstall(home.path(),state.path());
    let v=read(&home.path().join(".codex/hooks.json"));
    assert!(commands(&v).is_empty());
}

#[test]
fn cursor_approval_hooks_only_while_away(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".cursor")).unwrap();
    fs::write(home.path().join(".cursor/hooks.json"),br#"{"version":1,"hooks":{"beforeShellExecution":[{"command":"./mine.sh"}]}}"#).unwrap();
    // Not monitored yet: nothing changes.
    assert!(!installer::set_cursor_approvals(home.path(),state.path(),hook(),true).unwrap());
    managed_hooks::ensure_installed(home.path(),state.path(),&installer::plan_for("cursor",hook()).unwrap(),false).unwrap();
    assert!(installer::set_cursor_approvals(home.path(),state.path(),hook(),true).unwrap());
    let v=read(&home.path().join(".cursor/hooks.json"));
    let shell=v["hooks"]["beforeShellExecution"].as_array().unwrap();
    assert!(shell.iter().any(|h|h["command"]=="./mine.sh"),"user hook kept");
    let ours=shell.iter().find(|h|h["command"].as_str().is_some_and(managed_hooks::ours)).unwrap();
    assert_eq!((ours["timeout"].clone(),ours["failClosed"].clone()),(json!(330),json!(true)));
    assert!(v["hooks"]["beforeMCPExecution"].is_array());
    // Away off: approval hooks removed, monitoring and the user's hook stay.
    installer::set_cursor_approvals(home.path(),state.path(),hook(),false).unwrap();
    let v=read(&home.path().join(".cursor/hooks.json"));
    assert_eq!(v["hooks"]["beforeShellExecution"],json!([{"command":"./mine.sh"}]));
    assert!(v["hooks"].get("beforeMCPExecution").is_none());
    assert!(v["hooks"]["stop"].is_array());
}

#[test]
fn claude_status_line_is_wrapped_and_restored_exactly(){
    use pygg_sync_agent::statusline;
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".claude")).unwrap();
    let path=home.path().join(".claude/settings.json");
    let mine=json!({"type":"command","command":"~/.claude/my-status.sh","padding":2});
    fs::write(&path,serde_json::to_vec_pretty(&json!({"model":"opus","statusLine":mine})).unwrap()).unwrap();
    assert!(statusline::install(home.path(),state.path(),hook()).unwrap());
    let v=read(&path);
    let cmd=v["statusLine"]["command"].as_str().unwrap();
    assert!(cmd.starts_with("INPUT=$(cat);")&&cmd.contains("statusline >/dev/null 2>&1")&&cmd.contains("~/.claude/my-status.sh"),"{cmd}");
    assert_eq!(v["statusLine"]["padding"],2);assert_eq!(v["model"],"opus");
    assert!(!statusline::install(home.path(),state.path(),hook()).unwrap(),"idempotent");
    assert!(statusline::installed(home.path()));
    assert!(statusline::remove(home.path(),state.path()).unwrap());
    assert_eq!(read(&path)["statusLine"],mine,"restored exactly");
    // No status line before: ours prints the usage line; removing deletes the key.
    fs::write(&path,b"{\"model\":\"opus\"}").unwrap();
    statusline::install(home.path(),state.path(),hook()).unwrap();
    assert!(read(&path)["statusLine"]["command"].as_str().unwrap().contains("statusline --print || true"));
    statusline::remove(home.path(),state.path()).unwrap();
    assert!(read(&path).get("statusLine").is_none());
}

#[test]
fn new_agents_get_fail_open_hooks_in_their_own_config(){
    for (p,shell_ok) in [("gemini-cli","powershell"),("qwen-code","powershell"),("droid","cmd")]{
        let plan=installer::plan_for(p,hook()).unwrap();
        let cmds=commands(&plan["config"]);
        assert!(!cmds.is_empty());
        for c in &cmds{
            assert!(managed_hooks::ours(c)&&c.contains(&format!("{p} terminal")),"{c}");
            if cfg!(windows){
                match shell_ok{"powershell"=>assert!(c.starts_with("& '")&&c.ends_with("; exit 0"),"{c}"),_=>assert!(c.starts_with('"')&&!c.contains("||"),"{c}")}
            }else{assert!(c.ends_with("|| true"),"{c}");}
        }
    }
    let gemini=installer::plan_for("gemini-cli",hook()).unwrap();
    assert_eq!(gemini["config"]["hooks"]["AfterTool"][0]["matcher"],"*");
    assert_eq!(gemini["config"]["hooks"]["AfterAgent"][0]["hooks"][0]["timeout"],5000,"Gemini timeouts are ms");
    let qwen=installer::plan_for("qwen-code",hook()).unwrap();
    assert_eq!(qwen["config"]["hooks"]["PermissionRequest"][0]["hooks"][0]["timeout"],330);
    if cfg!(windows){assert_eq!(qwen["config"]["hooks"]["Stop"][0]["hooks"][0]["shell"],"powershell");}

    // Install into ~/.gemini/settings.json keeps the user's settings; removal leaves them.
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    fs::create_dir(home.path().join(".gemini")).unwrap();
    let path=home.path().join(".gemini/settings.json");
    fs::write(&path,br#"{"theme":"dark","hooks":{"AfterAgent":[{"hooks":[{"type":"command","command":"say done"}]}]}}"#).unwrap();
    assert_eq!(managed_hooks::ensure_installed(home.path(),state.path(),&gemini,false).unwrap()["changed"],true);
    assert_eq!(managed_hooks::semantic_state(home.path(),&gemini).unwrap()["state"],"installed");
    managed_hooks::ensure_removed(home.path(),state.path(),"gemini-cli").unwrap();
    let v=read(&path);assert_eq!(v["theme"],"dark");assert_eq!(commands(&v),vec!["say done".to_string()]);
}

#[test]
fn kiro_hooks_are_one_file_of_our_own(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    // A real file in a folder with a space, as in "Pygg Sync\runtime".
    let bin=home.path().join("Pygg Sync");fs::create_dir(&bin).unwrap();
    let exe=bin.join(if cfg!(windows){"pygg-sync-hook.exe"}else{"pygg-sync-hook"});fs::write(&exe,b"x").unwrap();
    let plan=installer::plan_for("kiro",&exe).unwrap();
    let hooks=plan["config"]["hooks"].as_array().unwrap();
    assert_eq!(plan["config"]["version"],"v1");
    for h in hooks{
        let c=h["action"]["command"].as_str().unwrap();
        assert!(c.contains(&format!("kiro kiro {}",h["trigger"].as_str().unwrap())),"{c}");
        if cfg!(windows){assert!(!c.contains(' ')||!c.split(" kiro kiro").next().unwrap().contains(' '),"short path, no quotes: {c}");}
        assert_eq!(h["enabled"],true);
    }
    // Detection also looks at the real PC (Kiro may be installed there), so give it ~/.kiro.
    fs::create_dir(home.path().join(".kiro")).unwrap();
    let r=installer::install(home.path(),state.path(),&exe);
    let kiro=r["agents"].as_array().unwrap().iter().find(|a|a["provider"]=="kiro").unwrap().clone();
    assert_eq!(kiro["state"],"installed","{r}");
    let file=home.path().join(".kiro/hooks/pygg-sync.json");
    assert_eq!(read(&file),plan["config"]);
    let s=installer::status(home.path(),Some(&exe));
    assert_eq!(s["agents"].as_array().unwrap().iter().find(|a|a["provider"]=="kiro").unwrap()["state"],"installed");
    installer::uninstall(home.path(),state.path());
    assert!(!file.exists());
}

fn fake_hook(home:&Path)->std::path::PathBuf{
    let bin=home.join("Pygg Sync");fs::create_dir_all(&bin).unwrap();
    let exe=bin.join(if cfg!(windows){"pygg-sync-hook.exe"}else{"pygg-sync-hook"});fs::write(&exe,b"x").unwrap();exe
}
fn agent<'a>(r:&'a Value,p:&str)->&'a Value{r["agents"].as_array().unwrap().iter().find(|a|a["provider"]==p).unwrap()}

#[test]
fn plugins_for_opencode_kilo_and_pi_are_our_own_files(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    let exe=fake_hook(home.path());
    for d in [".config/opencode",".config/kilo",".pi/agent"]{fs::create_dir_all(home.path().join(d)).unwrap();}
    // The user's own plugin stays.
    fs::create_dir_all(home.path().join(".config/opencode/plugins")).unwrap();
    fs::write(home.path().join(".config/opencode/plugins/mine.js"),"export default {}").unwrap();
    let r=installer::install(home.path(),state.path(),&exe);
    for p in ["opencode","kilo-code","pi"]{assert_eq!(agent(&r,p)["state"],"installed","{p}: {r}");}
    let js=fs::read_to_string(home.path().join(".config/opencode/plugins/pygg-sync.js")).unwrap();
    assert!(js.contains(r#"const PROVIDER = "opencode";"#)&&!js.contains("__PYGG_"),"{js}");
    assert!(js.contains(&serde_json::to_string(&exe.to_string_lossy()).unwrap()),"hook path is a JSON string literal");
    let kilo=fs::read_to_string(home.path().join(".config/kilo/plugin/pygg-sync.js")).unwrap();
    assert!(kilo.contains(r#"const PROVIDER = "kilo-code";"#));
    let pi=fs::read_to_string(home.path().join(".pi/agent/extensions/pygg-sync.ts")).unwrap();
    assert!(pi.contains(r#"const PROVIDER = "pi";"#)&&pi.contains("agent_settled"));
    let s=installer::status(home.path(),Some(&exe));
    for p in ["opencode","kilo-code","pi"]{assert_eq!(agent(&s,p)["state"],"installed");}
    // Idempotent, then removed without touching the user's plugin.
    assert_eq!(agent(&installer::install(home.path(),state.path(),&exe),"opencode")["changed"],false);
    installer::uninstall(home.path(),state.path());
    assert!(!home.path().join(".config/opencode/plugins/pygg-sync.js").exists());
    assert!(home.path().join(".config/opencode/plugins/mine.js").exists());
    assert!(!home.path().join(".pi/agent/extensions/pygg-sync.ts").exists());
}

#[test]
fn kimi_block_is_added_and_removed_without_touching_the_rest(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    let exe=fake_hook(home.path());
    fs::create_dir_all(home.path().join(".kimi-code")).unwrap();
    let cfg=home.path().join(".kimi-code/config.toml");
    let original="default_model = \"kimi-k2\"\n\n[[hooks]]\nevent = \"Stop\"\ncommand = \"say done\"\n";
    fs::write(&cfg,original).unwrap();
    let r=installer::install(home.path(),state.path(),&exe);
    assert_eq!(agent(&r,"kimi")["state"],"installed","{r}");
    let text=fs::read_to_string(&cfg).unwrap();
    // A TOML basic string, valid with the quoted POSIX form on macOS/Linux too.
    assert!(text.starts_with(original)&&text.contains("kimi terminal")&&text.contains("command = \"")&&text.matches("[[hooks]]").count()==7,"{text}");
    assert_eq!(agent(&installer::status(home.path(),Some(&exe)),"kimi")["state"],"installed");
    assert_eq!(agent(&installer::install(home.path(),state.path(),&exe),"kimi")["changed"],false);
    installer::uninstall(home.path(),state.path());
    assert_eq!(fs::read_to_string(&cfg).unwrap(),original);
}

#[test]
fn grok_and_qoder_hooks(){
    let home=tempfile::tempdir().unwrap();let state=tempfile::tempdir().unwrap();
    let exe=fake_hook(home.path());
    fs::create_dir_all(home.path().join(".grok")).unwrap();fs::create_dir_all(home.path().join(".qoder")).unwrap();
    fs::write(home.path().join(".qoder/settings.json"),br#"{"model":"auto"}"#).unwrap();
    let r=installer::install(home.path(),state.path(),&exe);
    assert_eq!(agent(&r,"grok")["state"],"installed","{r}");assert_eq!(agent(&r,"qoder")["state"],"installed","{r}");
    let g=read(&home.path().join(".grok/hooks/pygg-sync.json"));
    let c=g["hooks"]["Stop"][0]["hooks"][0]["command"].as_str().unwrap();
    if cfg!(windows){assert!(c.ends_with(" grok terminal")&&!c.contains('"')&&!c.contains('\''),"short path, no quotes: {c}");}
    else{assert!(c.starts_with('\'')&&c.ends_with(" grok terminal || true"),"POSIX form: {c}");}
    let q=read(&home.path().join(".qoder/settings.json"));
    assert_eq!(q["model"],"auto");assert!(q["hooks"]["UserPromptSubmit"].is_array());
    // Qoder runs hooks through Git Bash on Windows: quoted forward-slash path, as for Claude Code.
    let qc=q["hooks"]["Stop"][0]["hooks"][0]["command"].as_str().unwrap();
    if cfg!(windows){assert!(qc.starts_with('\'')&&!qc.contains('\\'),"bash form: {qc}");}
    installer::uninstall(home.path(),state.path());
    assert!(!home.path().join(".grok/hooks/pygg-sync.json").exists());
    assert_eq!(read(&home.path().join(".qoder/settings.json")),json!({"model":"auto"}));
}
