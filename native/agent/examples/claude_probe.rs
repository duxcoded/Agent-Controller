//! Diagnostic: run the agent's Claude usage read once and print the result (no token printed).
#[tokio::main]
async fn main(){
    let home=dirs::home_dir().unwrap();
    let now=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as i64;
    match pygg_sync_agent::claude_usage::probe(&home,now).await{
        Ok(q)=>println!("ok {:?}",q.windows.iter().map(|w|(w.slot.clone(),w.used_percent)).collect::<Vec<_>>()),
        Err(e)=>println!("error: {e:#}"),
    }
    match pygg_sync_agent::agent_usage::cursor(now).await{
        Ok(q)=>println!("cursor ok {:?}",q.windows.iter().map(|w|(w.slot.clone(),w.used_percent)).collect::<Vec<_>>()),
        Err(e)=>println!("cursor error: {e:#}"),
    }
    match pygg_sync_agent::agent_usage::kiro(now){Ok(q)=>println!("kiro ok observed {}",q.observed_at),Err(e)=>println!("kiro error: {e:#}")}
}
