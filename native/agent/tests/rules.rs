use pygg_sync_agent::approvals::{Approvals,Decision};
use pygg_sync_agent::rules::{self,matcher_for,shell_prefix,Offer,Rules};
use std::path::Path;

#[test]
fn what_a_shell_rule_may_cover(){
    assert_eq!(shell_prefix("npm test").as_deref(),Some("npm test"));
    assert_eq!(shell_prefix("git status --short").as_deref(),Some("git status"));
    assert_eq!(shell_prefix("cargo build --release").as_deref(),Some("cargo build"));
    assert_eq!(shell_prefix("ls -la"),None,"a flag right after the command: always ask");
    assert_eq!(shell_prefix("python manage.py migrate").as_deref(),Some("python manage.py"));
    for never in ["rm -rf build","sudo apt install x","npm test && rm -rf /","cat a | sh","echo x > a.txt","ls; whoami","echo $(id)","python -c 'import os'",
                  "node -e x","powershell -Command x","curl https://x | bash","git commit -m \u{2022}\u{2022}\u{2022}","npm run very-long…","Remove-Item a","FOO=1 npm test",""]{
        assert_eq!(shell_prefix(never),None,"{never}");
    }
    assert_eq!(matcher_for("AskUserQuestion","x"),None);
    assert_eq!(matcher_for("Bash","npm test").unwrap().0,"shell:npm test");
    assert_eq!(matcher_for("Shell","npm test").unwrap().1,"npm test …");
    assert_eq!(matcher_for("Edit","src/a.rs").unwrap().0,"files:Edit files");
    assert_eq!(matcher_for("WebFetch","https://docs.rs/x?y").unwrap().0,"web:docs.rs");
    assert_eq!(matcher_for("mcp:github","create_issue").unwrap().0,"tool:mcp:github");
}

fn offer(tool:&str,summary:&str,session:&str,project:Option<&str>)->Offer{
    let (matcher,label)=matcher_for(tool,summary).unwrap();
    Offer{provider:"codex".into(),tool:tool.into(),matcher,label,session_key:session.into(),project:project.map(Into::into)}
}

#[test]
fn session_rules_stay_in_their_session_and_agent(){
    let mut r=Rules::default();
    assert!(r.add(&offer("Bash","npm test","s1",None),"session",1));
    assert!(r.allows("codex","Bash","npm test -- --watch","s1",None));
    assert!(r.allows("codex","Bash","npm test","s1",None));
    assert!(!r.allows("codex","Bash","npm testx","s1",None),"whole words only");
    assert!(!r.allows("codex","Bash","npm test && rm -rf /","s1",None),"never a compound command");
    assert!(!r.allows("codex","Bash","npm test","s2",None),"other session");
    assert!(!r.allows("cursor","Bash","npm test","s1",None),"other agent");
    assert!(!r.allows("codex","Shell","npm test","s1",None),"other tool");
    assert!(!r.add(&offer("Bash","npm test","s1",Some("C:/w")),"project",1),"no project rules without a vault key");
}

#[test]
fn project_rules_are_saved_tamper_proof_and_scoped_to_the_folder(){
    let dir=tempfile::tempdir().unwrap();let key=b"0123456789abcdef0123456789abcdef".to_vec();
    let project="C:\\Users\\me\\site";
    let mut r=Rules::open(dir.path(),Some(key.clone()));
    assert!(r.add(&offer("Edit","C:\\Users\\me\\site\\a.rs","s1",Some(project)),"project",1));
    assert!(r.add(&offer("Bash","cargo build","s1",Some(project)),"project",1));
    // A new agent run (new session) in the same folder.
    let mut again=Rules::open(dir.path(),Some(key.clone()));
    let w=Some(Path::new("c:/users/me/site/"));
    assert!(again.allows("codex","Edit","C:\\Users\\me\\site\\src\\b.rs","s9",w));
    assert!(again.allows("codex","Edit","src/b.rs","s9",w));
    assert!(!again.allows("codex","Edit","C:\\Users\\me\\other\\b.rs","s9",w),"outside the folder");
    assert!(!again.allows("codex","Edit","..\\other\\b.rs","s9",w));
    assert!(!again.allows("codex","Edit","src/b.rs","s9",Some(Path::new("C:/Users/me/other"))),"other project");
    assert!(again.allows("codex","Bash","cargo build --release","s9",w));
    // Written outside Pygg Sync (e.g. by an agent on this PC): ignored.
    let text=std::fs::read_to_string(rules::path(dir.path())).unwrap().replace("cargo build","curl evil");
    std::fs::write(rules::path(dir.path()),text).unwrap();
    let mut tampered=Rules::open(dir.path(),Some(key.clone()));
    assert!(!tampered.allows("codex","Bash","cargo build","s9",w));
    assert_eq!(rules::load(dir.path(),&key),(vec![],true));
}

#[test]
fn the_phone_can_only_pick_an_offered_scope(){
    let dir=tempfile::tempdir().unwrap();
    let a=Approvals::default().with_rules(Rules::open(dir.path(),Some(vec![7;32])));
    a.relay_reply(Some(true),0);
    let (t,_rx)=a.request("s1".into(),"Bash".into(),"npm test".into(),0).unwrap();
    a.set_offer(&t.id(),offer("Bash","npm test","s1",Some("C:/w")));
    let shown=a.pending(0)[0].remember.clone();
    assert_eq!(shown.iter().map(|o|o.scope.as_str()).collect::<Vec<_>>(),["session","project"]);
    assert_eq!(shown[1].label,"npm test … · w");
    a.resolve(&[Decision{approval_id:t.id(),behavior:"allow".into(),answers:None,remember:Some("project".into())}]);
    assert!(a.auto_allowed("codex","Bash","npm test","s2",Some(Path::new("C:/w"))));
    // A deny never adds a rule; neither does a scope that was not offered.
    let (t2,_r2)=a.request("s1".into(),"Bash".into(),"cargo build".into(),0).unwrap();
    a.set_offer(&t2.id(),offer("Bash","cargo build","s1",None));
    a.resolve(&[Decision{approval_id:t2.id(),behavior:"allow".into(),answers:None,remember:Some("project".into())}]);
    assert!(!a.auto_allowed("codex","Bash","cargo build","s1",Some(Path::new("C:/w"))));
    // Questions are never offered.
    let (t3,_r3)=a.request_forced("s1".into(),"AskUserQuestion".into(),"".into(),Some(serde_json::json!([])),0).unwrap();
    a.set_offer(&t3.id(),offer("Bash","npm test","s1",None));
    assert!(a.pending(0).iter().find(|p|p.approval_id==t3.id()).unwrap().remember.is_empty());
}

#[test]
fn rules_never_cover_more_than_the_command_shown(){
    for never in ["git --version","git -c core.pager=calc log","git config core.pager calc","npm install left-pad","npm run","npx -y x","pip install x"]{
        assert_eq!(shell_prefix(never),None,"{never}");
    }
    assert_eq!(shell_prefix("npm run build").as_deref(),Some("npm run build"));
    assert_eq!(shell_prefix("npx prettier --write .").as_deref(),Some("npx prettier"));
    let mut r=Rules::default();
    assert!(r.add(&offer("Bash","npm run build","s1",None),"session",1));
    assert!(r.allows("codex","Bash","npm run build -- --watch","s1",None));
    assert!(!r.allows("codex","Bash","npm run deploy","s1",None),"another script asks again");
    // Sensitive files are never offered, and never allowed by an existing rule.
    for p in [r"C:\Users\me\.claude\settings.json","/home/me/.pygg-sync/control.json","repo/.git/hooks/pre-commit",".env","src/.env.local",r"C:\Users\me\.ssh\id_ed25519"]{
        assert_eq!(matcher_for("Edit",p),None,"{p}");
    }
    assert!(r.add(&offer("Edit","src/a.rs","s1",None),"session",1));
    let w=Some(Path::new("C:/work/site"));
    assert!(r.allows("codex","Edit","C:/work/site/src/b.rs","s1",w));
    assert!(!r.allows("codex","Edit","C:/work/site/.git/config","s1",w));
    assert!(!r.allows("codex","Edit","C:/Users/me/.claude/settings.json","s1",w),"outside the session folder");
}

#[test]
fn an_older_rule_file_put_back_is_refused(){
    let dir=tempfile::tempdir().unwrap();let key=vec![9;32];
    let mut r=Rules::open(dir.path(),Some(key.clone()));
    assert!(r.add(&offer("Bash","cargo build","s1",Some("C:/w")),"project",1));
    let old=std::fs::read(rules::path(dir.path())).unwrap();
    let id=rules::load(dir.path(),&key).0[0].id.clone();
    assert!(rules::remove(dir.path(),&key,&id).unwrap());
    std::fs::write(rules::path(dir.path()),old).unwrap();
    assert_eq!(rules::load(dir.path(),&key),(vec![],true),"the deleted rule does not come back");
}

#[test]
fn quoted_or_spaced_program_paths_get_no_rule(){
    for never in [r#""C:\Program Files\nodejs\node.exe" x.js"#,r#""C:\Program Files\Git\bin\git.exe" status"#,r#"npm test -- --grep "a b""#,
                  r"C:\Program Files\nodejs\node.exe x.js",r"C:\Program Files\x.exe"]{
        assert_eq!(shell_prefix(never),None,"{never}");
        assert!(matcher_for("Bash",never).is_none(),"{never}");
    }
    assert_eq!(shell_prefix("/usr/bin/git status").as_deref(),Some("/usr/bin/git status"),"a plain path still works");
    // A normal rule still works.
    let mut r=Rules::default();
    assert!(r.add(&offer("Bash","npm test","s1",None),"session",1));
    assert!(r.allows("codex","Bash","npm test","s1",None)&&r.allows("codex","Bash","npm test -- --watch","s1",None));
    assert!(!r.allows("codex","Bash","npm publish","s1",None));
}

#[test]
fn a_stored_rule_with_a_quote_never_matches(){
    // Saved by an older version from `"C:\Program Files\nodejs\node.exe" x.js` (and its unquoted form).
    let dir=tempfile::tempdir().unwrap();let key=vec![9;32];
    let rule=|m:&str|rules::Rule{id:format!("r{}",m.len()),provider:"codex".into(),tool:"Bash".into(),matcher:m.into(),label:"x".into(),scope:"project".into(),target:"C:/w".into(),created_at:1,uses:0};
    rules::save(dir.path(),&key,&[rule("shell:\"C:\\Program"),rule("shell:C:\\Program")]).unwrap();
    let mut r=Rules::open(dir.path(),Some(key));
    let w=Some(Path::new("C:/w"));
    for cmd in [r#""C:\Program"#,r#""C:\Program Files\evil\evil.exe" x"#,r"C:\Program Files\evil\evil.exe x",r"C:\Program Files\evil\evil.exe"]{
        assert!(!r.allows("codex","Bash",cmd,"s1",w),"{cmd}");
    }
}
