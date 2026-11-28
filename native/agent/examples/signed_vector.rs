//! Deterministic signed-command vectors for the phone (tests/fixtures/e2ee-vectors.json "signed_v1").
use pygg_sync_agent::{signed,trust::{to_hex,Phone,State}};
use pygg_sync_e2ee::Keys;
use serde_json::json;
fn main(){
    let pc=Keys::from_bytes(&[[3u8;32],[4u8;32]].concat()).unwrap();
    let phone=Keys::from_bytes(&[[5u8;32],[6u8;32]].concat()).unwrap();
    let device="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
    let (created,expires)=(1_800_000_000_000i64,1_800_000_120_000i64);
    let approval=pygg_sync_agent::approvals::Approval{approval_id:"0e7a5c2b-1111-4222-8333-444455556666".into(),session_key:"a".repeat(64),tool:"AskUserQuestion".into(),summary:"Pick a color".into(),
        created_at:created,expires_at:created+300_000,provider:Some("claude-code".into()),remember:vec![],
        questions:Some(json!([{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Blue","description":"calm"},{"label":"Red","description":""}]}]))};
    let digest=signed::approval_digest(&approval);
    let trust=State{epoch:1,required:true,phones:vec![Phone{id:"p1".into(),name:"Galaxy F52".into(),x25519:to_hex(&phone.public().x25519),ed25519:to_hex(&phone.public().ed25519),added_at:0,viewer_id:None,viewer_origin:None}]};
    let mut out=vec![];
    for (id,kind,extra) in [
        ("6a1d2c3b-0000-4000-8000-00000000000a","start",json!({"workspaceId":"ws-site","prompt":"Run the tests"})),
        ("6a1d2c3b-0000-4000-8000-00000000000b","decide",json!({"approvalId":approval.approval_id,"behavior":"allow","answers":{"Which color?":"Blue"},"approvalDigest":digest})),
        ("6a1d2c3b-0000-4000-8000-00000000000c","away",json!({"on":true}))]{
        let mut inner=json!({"commandId":id,"type":kind,"createdAt":created,"expires":expires});
        for (k,v) in extra.as_object().unwrap(){inner[k]=v.clone();}
        let ikm=format!("pygg-sync signed vector {kind}");
        let (envelope,pt,msg)=signed::seal_with_ephemeral(device,&pc.public().x25519,&phone,id,kind,created,expires,&inner,ikm.as_bytes()).unwrap();
        // The real PC accepts it.
        let e:signed::Envelope=serde_json::from_value(envelope.clone()).unwrap();
        signed::open(&e,device,&pc,&trust,created-1000,created+1000,&signed::Seen::default()).expect("PC accepts");
        out.push(json!({"kind":kind,"ephemeral_ikm":to_hex(ikm.as_bytes()),"inner_json":String::from_utf8(pt).unwrap(),"sig_message":to_hex(&msg),"envelope":envelope}));
    }
    println!("{}",serde_json::to_string_pretty(&json!({
        "note":"native/agent/examples/signed_vector.rs; every envelope is accepted by signed::open. The phone must reproduce sig_message, sig and ct (ct with the fixed ephemeral ikm and this exact inner_json bytes).",
        "pc_secret_keys":to_hex(&pc.to_bytes()[..]),"phone_secret_keys":to_hex(&phone.to_bytes()[..]),"device_id":device,
        "approval":{"approvalId":approval.approval_id,"sessionKey":approval.session_key,"tool":approval.tool,"summary":approval.summary,"questions":approval.questions},
        "approval_digest":digest,"commands":out})).unwrap());
}
