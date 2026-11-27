use pygg_sync_agent::health::{Outcome,SyncHealth};
#[test]
fn retry_is_bounded_and_success_resets_state(){
    let mut health=SyncHealth::default();
    assert_eq!(health.observe(Outcome::Unavailable,1000).as_secs(),2);
    assert_eq!(health.observe(Outcome::Unavailable,2000).as_secs(),4);
    for _ in 0..20{health.observe(Outcome::Unavailable,3000);}
    assert_eq!(health.retry_in_seconds,60);
    assert_eq!(health.observe(Outcome::Unauthorized,4000).as_secs(),60);
    assert_eq!(health.observe(Outcome::Accepted,5000).as_secs(),0);
    assert_eq!(health.last_success_at,Some(5000));assert_eq!(health.consecutive_failures,0);
}
