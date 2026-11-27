use crate::{discovery,local,relay,setup};
use serde_json::{json,Value};
use reqwest::{Client,Url};
use std::time::Duration;

async fn check(client:&Client,url:Url,token:Option<&str>,collector:bool)->Value{
    let mut request=client.get(url);
    if let Some(t)=token{request=request.bearer_auth(t);}
    let Ok(mut response)=request.send().await else{return json!({"status":"unreachable"});};
    if !response.status().is_success(){
        return json!({"status":if response.status().as_u16()==401{"unauthorized"}else{"unavailable"},"httpStatus":response.status().as_u16()});
    }
    let mut body=vec![];
    loop{match response.chunk().await{
        Ok(Some(chunk))=>{if body.len()+chunk.len()>16384{return json!({"status":"unexpected_response"});}body.extend_from_slice(&chunk);},
        Ok(None)=>break,Err(_)=>return json!({"status":"unreachable"}),
    }}
    let Ok(data)=serde_json::from_slice::<Value>(&body)else{return json!({"status":"unexpected_response"});};
    if collector&&data["mode"]!="development"{return json!({"status":"unexpected_response"});}
    if !collector&&!matches!(data["mode"].as_str(),Some("development"|"self-hosted")){return json!({"status":"unexpected_response"});}
    if collector{
        if data["collector"]!="enabled"||data["sessions"].as_u64().is_none()||data["observed"].as_u64().is_none(){return json!({"status":"unexpected_response"});}
        let snapshots=data["snapshots"].as_array().filter(|a|a.len()<=24).map(|rows|rows.iter().filter_map(|row|{
            let key=row["sessionKey"].as_str()?;
            if key.len()!=64||!key.bytes().all(|b|b.is_ascii_hexdigit()){return None;}
            let provider=row["provider"].as_str()?;let host=row["host"].as_str()?;
            if !pygg_sync_hook::supported(provider,host){return None;}
            let status=row["status"].as_str()?;
            if !matches!(status,"discovered"|"starting"|"running"|"waiting_input"|"waiting_approval"|"idle"|"rate_limited"|"failed"|"completed"|"interrupted"|"unknown"){return None;}
            let freshness=row["freshness"].as_str()?;
            if !matches!(freshness,"observed"|"stale"){return None;}
            let mut v=json!({"sessionKey":key,"provider":provider,"host":host,"status":status,"freshness":freshness,"lastObservedAt":row["lastObservedAt"].as_i64()?});
            if let Some(p)=row["project"].as_str().filter(|p|crate::contract::valid_project(p)){v["project"]=json!(p);}
            if let Some(a)=row["activity"].as_str().filter(|a|crate::contract::valid_activity(a)){v["activity"]=json!(a);}
            Some(v)
        }).collect::<Vec<_>>()).unwrap_or_default();
        let sync=&data["sync"];
        let last_outcome=sync["lastOutcome"].as_str().filter(|s|matches!(*s,"accepted"|"unauthorized"|"rate_limited"|"rejected"|"unavailable"));
        json!({"status":"reachable","sessions":data["sessions"],"observed":data["observed"],"runtime":data["runtime"].as_str().filter(|v|*v=="rust").unwrap_or("unspecified"),"snapshots":snapshots,"sync":{"lastOutcome":last_outcome,"lastSuccessAt":sync["lastSuccessAt"].as_i64(),"consecutiveFailures":sync["consecutiveFailures"].as_u64(),"retryInSeconds":sync["retryInSeconds"].as_u64()}})
    }else if data["status"]=="ok"{json!({"status":"reachable"})}else{json!({"status":"unexpected_response"})}
}
pub async fn run()->Value{
    // Without explicit environment, check the relay saved in the OS vault (app/CLI connect).
    if !relay::env_configured(){
        if let Ok(Some(c))=pygg_sync_vault::connection(){return run_with(Some(c.origin),pygg_sync_vault::collector().ok().flatten(),None).await;}
    }
    run_with(None,None,None).await
}
pub async fn run_with(origin:Option<String>,secret:Option<String>,collector_port:Option<u16>)->Value{
    let detected=tokio::task::spawn_blocking(||discovery::inventory().1).await.unwrap_or_default();
    let client=Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_millis(1500)).build();
    let mut relay_status=json!({"status":"unavailable"});let mut collector_status=relay_status.clone();
    if let Ok(client)=client{
        let endpoint=match &origin{Some(o)=>Some(relay::remote_endpoint(o)),None if relay::env_configured()=>Some(relay::configured_endpoint()),None=>None};
        if endpoint.is_none(){relay_status=json!({"status":"not_configured"});}
        else if let Some(Ok(mut url))=endpoint{
            url.set_path("/health");relay_status=check(&client,url,None,false).await;
        }else{relay_status=json!({"status":"invalid_local_endpoint"});}
        let port=collector_port.or_else(||std::env::var("PYGG_SYNC_COLLECTOR_PORT").unwrap_or_else(|_|"8788".into()).parse::<u16>().ok()).filter(|p|*p!=0);
        let token=secret.or_else(||local::token("PYGG_SYNC_COLLECTOR_TOKEN").ok().filter(|v|relay::configured_token().ok().as_ref()!=Some(v)))
            .or_else(||pygg_sync_vault::collector().ok().flatten());
        collector_status=match (port,token){
            (None,_)=>json!({"status":"invalid_port"}),
            (_,None)=>json!({"status":"token_not_configured"}),
            (Some(port),Some(token))=>check(&client,Url::parse(&format!("http://127.0.0.1:{port}/v1/status")).expect("fixed local URL"),Some(&token),true).await,
        };
    }
    json!({"platform":local::platform(),"relay":relay_status,"collector":collector_status,"detected":detected,"connectors":setup::catalog(),"notes":["Installation candidates do not establish active sessions or hook setup."]})
}
