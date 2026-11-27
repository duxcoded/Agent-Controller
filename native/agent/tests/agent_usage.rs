use pygg_sync_agent::agent_usage::{kiro_from,cursor_from};
use serde_json::json;

#[test]
fn kiro_cached_credits_become_a_monthly_reading_with_their_own_age(){
    let now=1_795_680_000_000;
    // The shape Kiro 1.x keeps under `kiro.kiroAgent` (seen on a real PC).
    let v=json!({"kiro.resourceNotifications.usageState":{"usageBreakdowns":[{"type":"CREDIT","unit":"INVOCATIONS","currentUsage":12.5,"usageLimit":50,"percentageUsed":25.0,"resetDate":"2026-12-01T00:00:00.000Z","extraCredits":[]}],"timestamp":1_795_676_648_666i64},"lastSelectedAutonomyMode":"x"});
    let q=kiro_from(&v,now).unwrap();
    assert_eq!((q.provider.as_str(),q.observed_at),("kiro",1_795_676_648_666));
    assert_eq!((q.windows[0].slot.as_str(),q.windows[0].used_percent,q.windows[0].resets_at),("monthly",25,Some(1_796_083_200)));
    // Without percentageUsed, used/limit is used.
    let mut w=v.clone();w["kiro.resourceNotifications.usageState"]["usageBreakdowns"][0].as_object_mut().unwrap().remove("percentageUsed");
    assert_eq!(kiro_from(&w,now).unwrap().windows[0].used_percent,25);
    // A monthly figure is kept with its age for up to 7 days.
    assert!(kiro_from(&v,1_795_676_648_666+10*3_600_000).is_ok());
    assert!(kiro_from(&v,1_795_676_648_666+8*86_400_000).is_err());
    assert!(kiro_from(&json!({"lastSelectedAutonomyMode":"x"}),now).is_err());
}

#[test]
fn cursor_period_usage_becomes_a_monthly_reading(){
    let now=1_795_680_000_000;
    let v=json!({"billingCycleStart":"1793000000000","billingCycleEnd":"1795592000000","planUsage":{"totalPercentUsed":63.4,"autoPercentUsed":10.0}});
    let q=cursor_from(&v,now).unwrap();
    assert_eq!(q.provider,"cursor");
    assert_eq!((q.windows[0].slot.as_str(),q.windows[0].used_percent,q.windows[0].window_minutes,q.windows[0].resets_at),("monthly",63,Some(43_200),Some(1_795_592_000)));
    assert!(cursor_from(&json!({"planUsage":{}}),now).is_err());
}
