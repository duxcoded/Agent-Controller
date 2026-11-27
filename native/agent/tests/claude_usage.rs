use pygg_sync_agent::claude_usage::{normalize,token};
use serde_json::json;

#[test]
fn anthropic_usage_becomes_the_status_line_quota(){
    let now=1_795_680_000_000;
    let v=json!({"five_hour":{"utilization":40.0,"resets_at":"2026-11-26T11:00:00.950009+00:00"},
        "seven_day":{"utilization":56.4,"resets_at":"2026-11-30T20:00:00+00:00"},"seven_day_opus":null,"extra_usage":{"is_enabled":false}});
    let q=normalize(&v,now).unwrap();
    assert_eq!(q.provider,"claude-code");
    let w:Vec<_>=q.windows.iter().map(|w|(w.slot.as_str(),w.used_percent,w.window_minutes,w.resets_at)).collect();
    assert_eq!(w,vec![("five_hour",40,Some(300),Some(1_795_690_800)),("seven_day",56,Some(10080),Some(1_796_068_800))]);
    // Nothing usable: refused rather than shown as 0 %.
    assert!(normalize(&json!({"five_hour":null,"seven_day":null}),now).is_err());
}

#[test]
fn only_a_current_sign_in_is_used(){
    let dir=tempfile::tempdir().unwrap();
    let now=1_795_680_000_000;
    assert!(token(dir.path(),now).is_none(),"no file");
    std::fs::create_dir(dir.path().join(".claude")).unwrap();
    let write=|expires:i64|std::fs::write(dir.path().join(".claude/.credentials.json"),
        json!({"claudeAiOauth":{"accessToken":"tok-123","refreshToken":"r","expiresAt":expires}}).to_string()).unwrap();
    write(now+3_600_000);
    assert_eq!(token(dir.path(),now).as_deref(),Some("tok-123"));
    write(now+30_000);
    assert!(token(dir.path(),now).is_none(),"about to expire: never refreshed by Pygg Sync");
}
