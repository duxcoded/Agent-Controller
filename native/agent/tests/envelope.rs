use pygg_sync_agent::envelope::{open_heartbeat,open_reply,seal_heartbeat,seal_reply,skeleton,Unverified};
use pygg_sync_e2ee::{sha256,Keys};
use serde_json::json;

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
fn id(k:&Keys)->String{sha256(&k.public().ed25519)[..8].iter().map(|b|format!("{b:02x}")).collect()}
fn heartbeat()->serde_json::Value{json!({
    "protocol":1,"deviceId":DEVICE,"name":"studio","platform":"win32","providers":[],
    "sessions":[{"sessionKey":"a".repeat(64),"seq":3,"status":"idle","lastKnownStatus":"idle","freshness":"observed","lastObservedAt":1,"source":"official_hook","pendingCount":0,"provider":"claude-code","host":"terminal","project":"secret-project","activity":"Bash","lastReply":"The password reset flow is done"}],
    "approvals":[{"approvalId":"11111111-1111-4111-8111-111111111111","sessionKey":"a".repeat(64),"tool":"Bash","summary":"rm -rf build","createdAt":1,"expiresAt":2,"provider":"claude-code"}],
    "workspaces":[{"id":"ws-1","name":"secret-folder"}],
    "managed":[{"managedId":"22222222-2222-4222-8222-222222222222","workspaceId":"ws-1","sessionKey":null,"status":"idle","activity":"Edit","lastMessage":"Fixed the login bug","startedAt":1,"updatedAt":2}],
    "queues":[{"workspaceId":"ws-1","paused":false,"reason":null,"resumeAt":null,"tasks":[{"taskId":"33333333-3333-4333-8333-333333333333","position":0,"state":"queued","preview":"deploy to prod","createdAt":1,"updatedAt":1}]}],
    "projects":[{"projectId":"0123456789abcdef","name":"secret-project"}],
    "quotas":[{"provider":"codex"}],"signed":true,"trustedPhones":[]
})}

#[test]
fn the_skeleton_keeps_ids_and_states_only(){
    let s=serde_json::to_string(&skeleton(&heartbeat())).unwrap();
    for secret in ["secret-project","secret-folder","password","rm -rf","login bug","deploy to prod","Bash","Edit","codex"]{
        assert!(!s.contains(secret),"{secret} leaked: {s}");
    }
    assert!(!s.contains("studio"),"the PC name is in the box only");
    for kept in ["11111111-1111-4111-8111-111111111111","22222222-2222-4222-8222-222222222222","33333333-3333-4333-8333-333333333333","\"idle\""]{
        assert!(s.contains(kept),"{kept} missing");
    }
}

#[test]
fn a_trusted_phone_opens_the_box_and_nothing_else_does(){
    let (pc,phone,other)=(Keys::generate(),Keys::generate(),Keys::generate());
    let key=[7u8;16];
    let targets=vec![(id(&phone),phone.public().x25519)];
    let hb=seal_heartbeat(DEVICE,5,9,&key,&targets,&pc,&heartbeat()).unwrap();
    let wire=serde_json::to_string(&hb).unwrap();
    assert!(!wire.contains("secret-project")&&!wire.contains("rm -rf"),"no plaintext on the wire");
    let pc_ed=pc.public().ed25519;
    let (e,s,full)=open_heartbeat(DEVICE,&pc_ed,&phone,(0,0),&hb).unwrap();
    assert_eq!((e,s),(5,9));
    assert_eq!(full,heartbeat());
    // Same heartbeat fetched again is fine; an older one is a replay.
    assert!(open_heartbeat(DEVICE,&pc_ed,&phone,(5,9),&hb).is_ok());
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(5,10),&hb).unwrap_err(),Unverified::Replay);
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(6,0),&hb).unwrap_err(),Unverified::Replay);
    // A phone that is not in the keys list cannot read it.
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&other,(0,0),&hb).unwrap_err(),Unverified::NotForThisPhone);
    // Another PC's key, another device id, or any changed byte: not verified.
    assert_eq!(open_heartbeat(DEVICE,&other.public().ed25519,&phone,(0,0),&hb).unwrap_err(),Unverified::Signature);
    assert_eq!(open_heartbeat("6f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f",&pc_ed,&phone,(0,0),&hb).unwrap_err(),Unverified::Signature);
    for field in ["epoch","seq"]{let mut t=hb.clone();t["e2ee"][field]=json!(hb["e2ee"][field].as_u64().unwrap()+1);assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(0,0),&t).unwrap_err(),Unverified::Signature);}
    let mut t=hb.clone();let b=t["e2ee"]["box"].as_str().unwrap().to_string();
    t["e2ee"]["box"]=json!(format!("{}{}",if b.starts_with('A'){"B"}else{"A"},&b[1..]));
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(0,0),&t).unwrap_err(),Unverified::Signature);
    // Dropping a phone's key from the list breaks the signature too.
    let mut t=hb.clone();t["e2ee"]["keys"]=json!([]);
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(0,0),&t).unwrap_err(),Unverified::Signature);
    // No envelope at all: nothing to show.
    assert_eq!(open_heartbeat(DEVICE,&pc_ed,&phone,(0,0),&skeleton(&heartbeat())).unwrap_err(),Unverified::Shape);
}

#[test]
fn the_box_size_is_padded(){
    let (pc,phone)=(Keys::generate(),Keys::generate());
    let targets=vec![(id(&phone),phone.public().x25519)];
    let len=|v:&serde_json::Value|seal_heartbeat(DEVICE,1,1,&[1;16],&targets,&pc,v).unwrap()["e2ee"]["box"].as_str().unwrap().len();
    let mut small=heartbeat();small["name"]=json!("a");
    let mut bigger=heartbeat();bigger["name"]=json!("a".repeat(90));
    assert_eq!(len(&small),len(&bigger));
}

#[test]
fn replies_are_for_the_phone_that_asked(){
    let (pc,phone,other)=(Keys::generate(),Keys::generate(),Keys::generate());
    let cmd="44444444-4444-4444-8444-444444444444";
    let body=json!({"commandId":cmd,"messages":[{"role":"assistant","text":"secret reply","at":null}],"truncated":false});
    let p=phone.public();
    let sealed=seal_reply(DEVICE,cmd,&p.x25519,&p.ed25519,&pc,&body).unwrap();
    assert!(!sealed.to_string().contains("secret reply"));
    assert_eq!(open_reply(DEVICE,&pc.public().ed25519,&phone,&sealed).unwrap(),body);
    assert!(open_reply(DEVICE,&pc.public().ed25519,&other,&sealed).is_err());
    assert_eq!(open_reply(DEVICE,&other.public().ed25519,&phone,&sealed).unwrap_err(),Unverified::Signature);
    let mut moved=sealed.clone();moved["commandId"]=json!("55555555-5555-4555-8555-555555555555");
    assert_eq!(open_reply(DEVICE,&pc.public().ed25519,&phone,&moved).unwrap_err(),Unverified::Signature);
}

#[test]
fn print_sealed_for_the_relay_parser(){
    if std::env::var("PYGG_PRINT_SEALED").is_err(){return}
    let (pc,phone)=(Keys::generate(),Keys::generate());
    let mut hb=heartbeat();hb["providers"]=json!([{"id":"claude-code","detected":true},{"id":"codex","detected":false}]);
    hb["approvals"][0]["createdAt"]=json!(1_800_000_000_000i64);hb["approvals"][0]["expiresAt"]=json!(1_800_000_100_000i64);
    hb.as_object_mut().unwrap().remove("projects");hb.as_object_mut().unwrap().remove("quotas");
    println!("SEALED:{}",seal_heartbeat(DEVICE,3,1,&[9;16],&[(id(&phone),phone.public().x25519)],&pc,&hb).unwrap());
}

/// Writes tests/fixtures/e2ee-step4.json for the phone's tests (PYGG_WRITE_FIXTURE=1).
#[test]
fn write_phone_fixture(){
    if std::env::var("PYGG_WRITE_FIXTURE").is_err(){return}
    let pc=Keys::from_bytes(&[[1u8;32],[2u8;32]].concat()).unwrap();
    let phone=Keys::from_bytes(&[[3u8;32],[4u8;32]].concat()).unwrap();
    let hb=heartbeat();
    let sealed=seal_heartbeat(DEVICE,3,1,&[9;16],&[(id(&phone),phone.public().x25519)],&pc,&hb).unwrap();
    let cmd="44444444-4444-4444-8444-444444444444";
    let body=json!({"commandId":cmd,"messages":[{"role":"assistant","text":"secret reply","at":null}],"truncated":false});
    let reply=seal_reply(DEVICE,cmd,&phone.public().x25519,&phone.public().ed25519,&pc,&body).unwrap();
    let hex=|b:&[u8]|b.iter().map(|x|format!("{x:02x}")).collect::<String>();
    let f=json!({"note":"docs/51 step 4: open these on the phone (envelope.rs open_heartbeat / open_reply)",
        "deviceId":DEVICE,"pcEd25519":hex(&pc.public().ed25519),"phoneKeys":hex(&phone.to_bytes()[..]),"phoneId":id(&phone),
        "heartbeat":sealed,"heartbeatPlain":hb,"reply":reply,"replyPlain":body});
    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"),"/../../tests/fixtures/e2ee-step4.json"),serde_json::to_string_pretty(&f).unwrap()).unwrap();
}
