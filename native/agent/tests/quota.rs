use pygg_sync_agent::quota::{normalize,QUOTA_TTL};
use serde_json::json;
#[test]
fn quota_does_not_guess_window_identity_or_access(){
    let q=normalize(&json!({"accountId":"private-account","ordinaryUsageAllowed":null,"rateLimits":{"limitId":"codex","primary":{"usedPercent":88,"windowDurationMins":10080,"resetsAt":2000000000},"secondary":null}}),1000).unwrap();
    assert_eq!(q.windows.len(),1);assert_eq!(q.windows[0].window_minutes,Some(10080));assert_eq!(q.ordinary_usage_allowed,None);
    assert!(!serde_json::to_string(&q).unwrap().contains("private-account"));assert!(!q.valid(1000+QUOTA_TTL));
}
#[test]
fn codex_bucket_preferred_and_other_buckets_not_merged(){
    let q=normalize(&json!({"ordinaryUsageAllowed":false,"rateLimits":{"limitId":"codex_other","primary":{"usedPercent":1}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":80}}}}),1000).unwrap();
    assert_eq!(q.windows[0].used_percent,80);assert_eq!(q.ordinary_usage_allowed,Some(false));
    assert!(normalize(&json!({"rateLimits":{"limitId":"codex_other","primary":{"usedPercent":1}}}),1000).is_err());
}
