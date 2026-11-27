use pygg_sync_agent::{contract::{Event,now_ms},projects::{self,Check,Projects},store::Store};
use pygg_sync_hook::{check_command,test_check};
use std::{process::Command,sync::Arc};

#[test]
fn test_and_build_summaries_from_real_output(){
    let cases=[
        ("cargo test","test result: ok. 41 passed; 0 failed; 0 ignored\ntest result: ok. 16 passed; 0 failed;",false,(Some(57),Some(0),true)),
        ("cargo test -p x","test result: FAILED. 3 passed; 2 failed; 0 ignored",false,(Some(3),Some(2),false)),
        ("npm test","ℹ tests 66\nℹ pass 66\nℹ fail 0",false,(Some(66),Some(0),true)),
        ("npx jest","Tests:       1 failed, 12 passed, 13 total",false,(Some(12),Some(1),false)),
        ("python -m pytest -q","==== 10 passed, 1 failed in 0.52s ====",false,(Some(10),Some(1),false)),
        ("flutter test","00:13 +83: All tests passed!",false,(Some(83),Some(0),true)),
        ("flutter test","00:09 +40 -2: Some tests failed.",false,(Some(40),Some(2),false)),
        ("cargo build --release","error[E0308]: mismatched types",false,(None,None,false)),
        ("npm run build","vite v6 building for production...\n✓ built in 3.24s",false,(None,None,true)),
        ("cargo test","",true,(None,None,false)),
    ];
    for (cmd,out,interrupted,(p,f,ok)) in cases{
        let c=test_check(cmd,out,interrupted).unwrap_or_else(||panic!("{cmd}"));
        assert_eq!((c.passed,c.failed,c.ok),(p,f,ok),"{cmd}: {out}");
    }
    assert_eq!(check_command("cd x && go test ./..."),Some(("test","go")));
    assert_eq!(check_command("ls -la"),None);
    assert_eq!(check_command("git commit -m 'run tests'"),None);
}

fn git(dir:&std::path::Path,args:&[&str]){
    let ok=Command::new("git").arg("-C").arg(dir).args(["-c","user.email=t@example.com","-c","user.name=t"]).args(args).output().unwrap().status.success();
    assert!(ok,"git {args:?}");
}

#[tokio::test]
async fn git_status_numstat_and_diff_on_request(){
    let repo=tempfile::tempdir().unwrap();
    git(repo.path(),&["init","-q","-b","main"]);
    std::fs::write(repo.path().join("a.txt"),"one\n").unwrap();
    std::fs::write(repo.path().join("gone.txt"),"x\n").unwrap();
    git(repo.path(),&["add","."]);git(repo.path(),&["commit","-q","-m","init"]);
    std::fs::write(repo.path().join("a.txt"),"one\ntwo\napi_key=abcdef1234567890ABCDEF\n").unwrap();
    std::fs::remove_file(repo.path().join("gone.txt")).unwrap();
    std::fs::write(repo.path().join("new.txt"),"fresh\n").unwrap();

    let g=projects::summary(repo.path()).await.unwrap();
    assert_eq!(g.branch.as_deref(),Some("main"));
    let by=|p:&str|g.files.iter().find(|f|f.path==p).unwrap().clone();
    assert_eq!((by("a.txt").status.as_str(),by("a.txt").added,by("a.txt").deleted),("M",Some(2),Some(0)));
    assert_eq!(by("gone.txt").status,"D");
    assert_eq!(by("new.txt").status,"?");

    let state=tempfile::tempdir().unwrap();
    let p=Arc::new(Projects::open(&state.path().join("projects.sqlite")).unwrap());
    let workdir=repo.path().to_str().unwrap();
    p.observe(workdir,"repo",Some(&Check{kind:"test".into(),tool:"cargo".into(),passed:Some(3),failed:Some(0),ok:true}),now_ms()).unwrap();
    projects::refresh(&p,now_ms()).await;
    let v=&p.views()[0];
    assert_eq!(v.name,"repo");assert_eq!(v.last_check.as_ref().unwrap().passed,Some(3));
    assert!(!serde_json::to_string(&p.views()).unwrap().contains(workdir.trim_end_matches(['/','\\'])),"the folder path never leaves the PC");
    let (diff,truncated)=p.diff(&v.project_id,"a.txt").await.unwrap();
    assert!(diff.contains("+two")&&!truncated,"{diff}");
    assert!(!diff.contains("abcdef1234567890ABCDEF"),"secrets masked");
    let (fresh,_)=p.diff(&v.project_id,"new.txt").await.unwrap();
    assert!(fresh.contains("+fresh"),"{fresh}");
    assert!(p.diff(&v.project_id,"../outside.txt").await.is_err(),"only files in the changed list");
    assert!(p.diff(&v.project_id,".git/config").await.is_err());
    let big="x".repeat(80)+"\n";
    assert!(projects::clip_diff(&big.repeat(400)).1,"cut at 20 KB");
}

#[tokio::test]
async fn diff_works_for_a_project_in_a_subfolder_of_the_repo(){
    let repo=tempfile::tempdir().unwrap();
    git(repo.path(),&["init","-q","-b","main"]);
    std::fs::create_dir_all(repo.path().join("app/src")).unwrap();
    std::fs::write(repo.path().join("top.txt"),"one\n").unwrap();
    std::fs::write(repo.path().join("app/src/lib.txt"),"a\n").unwrap();
    git(repo.path(),&["add","."]);git(repo.path(),&["commit","-q","-m","init"]);
    std::fs::write(repo.path().join("top.txt"),"one\nroot change\n").unwrap();
    std::fs::write(repo.path().join("app/src/lib.txt"),"a\nsub change\n").unwrap();
    std::fs::write(repo.path().join("app/new.txt"),"brand new\n").unwrap();

    let state=tempfile::tempdir().unwrap();
    let p=Arc::new(Projects::open(&state.path().join("projects.sqlite")).unwrap());
    let sub=repo.path().join("app");
    p.observe(sub.to_str().unwrap(),"app",None,now_ms()).unwrap();
    projects::refresh(&p,now_ms()).await;
    let v=&p.views()[0];
    let paths:Vec<&str>=v.files.iter().map(|f|f.path.as_str()).collect();
    assert!(paths.contains(&"top.txt")&&paths.contains(&"app/src/lib.txt")&&paths.contains(&"app/new.txt"),"{paths:?}");
    let (d,_)=p.diff(&v.project_id,"top.txt").await.unwrap();
    assert!(d.contains("+root change"),"root-level file: {d}");
    let (d,_)=p.diff(&v.project_id,"app/src/lib.txt").await.unwrap();
    assert!(d.contains("+sub change"),"file inside the subfolder: {d}");
    let (d,_)=p.diff(&v.project_id,"app/new.txt").await.unwrap();
    assert!(d.contains("+brand new"),"untracked file: {d}");
}

#[test]
fn workdir_is_stored_locally_but_not_in_the_snapshot(){
    let dir=tempfile::tempdir().unwrap();
    let mut store=Store::open(&dir.path().join("s.sqlite")).unwrap();
    let now=now_ms();
    let e:Event=serde_json::from_value(serde_json::json!({"version":1,"eventId":uuid::Uuid::new_v4().to_string(),"provider":"claude-code","host":"terminal",
        "nativeSessionHash":"a".repeat(64),"kind":"tool_activity","observedAt":now,"project":"site","activity":"Bash",
        "workdir":if cfg!(windows){"C:\\Users\\me\\site"}else{"/home/me/site"},"check":{"kind":"test","tool":"npm","passed":5,"failed":0,"ok":true}})).unwrap();
    e.validate(now).unwrap();
    store.ingest(&e,"5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f",now).unwrap();
    let snap=serde_json::to_string(&store.snapshot(now).unwrap()).unwrap();
    assert!(!snap.contains("Users")&&!snap.contains("/home/me"),"{snap}");
    let mut bad=e.clone();bad.workdir=Some("relative/path".into());
    assert!(bad.validate(now).is_err());
    let mut bad=e.clone();bad.kind="turn_started".into();bad.activity=None;
    assert!(bad.validate(now).is_err(),"checks only on tool events");
}
