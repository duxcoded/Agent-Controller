use serde::Serialize;
use std::time::Duration;
#[derive(Clone,Copy,Debug,PartialEq,Eq)]
pub enum Outcome{Accepted,Unauthorized,RateLimited,Rejected,Unavailable}
impl Outcome{fn label(self)->&'static str{match self{Self::Accepted=>"accepted",Self::Unauthorized=>"unauthorized",Self::RateLimited=>"rate_limited",Self::Rejected=>"rejected",Self::Unavailable=>"unavailable"}}}
#[derive(Clone,Serialize,Default)]
#[serde(rename_all="camelCase")]
pub struct SyncHealth{
    pub last_attempt_at:Option<i64>,pub last_success_at:Option<i64>,
    pub consecutive_failures:u32,pub last_outcome:Option<&'static str>,pub retry_in_seconds:u64,
}
impl SyncHealth{
    pub fn observe(&mut self,outcome:Outcome,now:i64)->Duration{
        self.last_attempt_at=Some(now);self.last_outcome=Some(outcome.label());
        let seconds=if outcome==Outcome::Accepted{
            self.last_success_at=Some(now);self.consecutive_failures=0;0
        }else{
            self.consecutive_failures=self.consecutive_failures.saturating_add(1);
            if matches!(outcome,Outcome::Unauthorized|Outcome::Rejected|Outcome::RateLimited){60}else{(2u64.pow(self.consecutive_failures.min(6))).min(60)}
        };
        self.retry_in_seconds=seconds;Duration::from_secs(seconds)
    }
}
