use crate::{contract::{Event,now_ms},store::Store};
use axum::{Router,extract::{State,DefaultBodyLimit},http::{HeaderMap,StatusCode},body::Bytes,response::{IntoResponse,Response},routing::{get,post},Json};
use serde_json::{json,Value};
use std::{sync::{Arc,Mutex},time::Duration};
use subtle::ConstantTimeEq;
use tokio::sync::Notify;
use tower_http::timeout::TimeoutLayer;

#[derive(Clone)]
pub struct Collector{pub store:Arc<Mutex<Store>>,pub device:String,pub token:String,pub changed:Arc<Notify>,pub health:Arc<Mutex<crate::health::SyncHealth>>,pub quota:Arc<Mutex<std::collections::HashMap<String,crate::quota::Quota>>>,pub approvals:crate::approvals::Approvals,pub runner:Option<crate::control::Runner>,pub projects:Option<Arc<crate::projects::Projects>>}
fn reply(status:StatusCode,value:Value)->Response{
    (status,[("cache-control","no-store"),("x-content-type-options","nosniff")],Json(value)).into_response()
}
fn authorized(headers:&HeaderMap,token:&str)->Result<(),StatusCode>{
    if headers.contains_key("origin")||headers.contains_key("sec-fetch-site"){return Err(StatusCode::FORBIDDEN);}
    let given=headers.get("authorization").and_then(|v|v.to_str().ok()).unwrap_or("");
    let expected=format!("Bearer {token}");
    if given.as_bytes().ct_eq(expected.as_bytes()).into(){Ok(())}else{Err(StatusCode::UNAUTHORIZED)}
}
async fn observe(State(state):State<Collector>,headers:HeaderMap,body:Bytes)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    if headers.get("content-type").and_then(|v|v.to_str().ok())!=Some("application/json"){return reply(StatusCode::UNSUPPORTED_MEDIA_TYPE,json!({"error":"unsupported_media_type"}));}
    let now=now_ms();
    let Ok(event)=Event::parse(&body,now)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_event"}));};
    let kind=event.kind.clone();let key=event.key(&state.device).ok();
    // Project folder (local only) and the latest test/build result, for FR-08.
    if let (Some(p),Some(w))=(&state.projects,&event.workdir){
        let name=event.project.clone().or_else(||pygg_sync_hook::project_name(w));
        if let Some(name)=name{let _=p.observe(w,&name,event.check.as_ref(),now);}
    }
    let store=state.store.clone();let device=state.device.clone();
    let outcome=tokio::task::spawn_blocking(move||{
        let mut store=store.lock().map_err(|_|anyhow::anyhow!("store_unavailable"))?;
        store.ingest(&event,&device,now)
    }).await;
    match outcome{
        Ok(Ok(receipt))=>{
            if receipt.status=="accepted"{
                // The session moved on, so any prompt it had was answered on the PC.
                if matches!(kind.as_str(),"tool_activity"|"turn_ended"|"failed"|"interrupted"|"source_disconnected"|"turn_started"){if let Some(k)=&key{state.approvals.cancel_session(k);}}
                state.changed.notify_one();
            }
            let code=if matches!(receipt.status,"conflict"|"out_of_order"){StatusCode::CONFLICT}else{StatusCode::OK};
            reply(code,json!(receipt))
        }
        _=>reply(StatusCode::SERVICE_UNAVAILABLE,json!({"error":"store_unavailable"})),
    }
}
async fn status(State(state):State<Collector>,headers:HeaderMap)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    let store=state.store.clone();
    match tokio::task::spawn_blocking(move||{
        let guard=store.lock().map_err(|_|anyhow::anyhow!("store_unavailable"))?;
        let now=now_ms();
        Ok::<_,anyhow::Error>((guard.counts(now)?,guard.snapshot(now)?))
    }).await{
        Ok(Ok(((total,fresh),snapshots)))=>{
            let health=state.health.lock().map(|h|h.clone()).unwrap_or_default();
            reply(StatusCode::OK,json!({"mode":"development","collector":"enabled","connectors":["claude-code","codex","cursor","github-copilot","windsurf","antigravity"],"sessions":total,"observed":fresh,"runtime":"rust","sync":health,"snapshots":snapshots}))
        },
        _=>reply(StatusCode::SERVICE_UNAVAILABLE,json!({"error":"store_unavailable"})),
    }
}
async fn share_usage(State(state):State<Collector>,headers:HeaderMap,body:Bytes)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    if headers.get("content-type").and_then(|v|v.to_str().ok())!=Some("application/json"){return reply(StatusCode::UNSUPPORTED_MEDIA_TYPE,json!({"error":"unsupported_media_type"}));}
    let Ok(quota)=serde_json::from_slice::<crate::quota::Quota>(&body)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_quota"}));};
    if !quota.valid(now_ms()){return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_quota"}));}
    let Ok(mut current)=state.quota.lock()else{return reply(StatusCode::SERVICE_UNAVAILABLE,json!({"error":"unavailable"}));};
    if current.get(&quota.provider).is_some_and(|q|q.observed_at>quota.observed_at){return reply(StatusCode::CONFLICT,json!({"error":"older_quota"}));}
    // Unchanged numbers do not need a heartbeat.
    let same=current.get(&quota.provider).is_some_and(|q|serde_json::to_value(&q.windows).ok()==serde_json::to_value(&quota.windows).ok());
    current.insert(quota.provider.clone(),quota);
    if !same{state.changed.notify_one();}
    reply(StatusCode::OK,json!({"accepted":true}))
}
async fn clear_usage(State(state):State<Collector>,headers:HeaderMap)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    let Ok(mut current)=state.quota.lock()else{return reply(StatusCode::SERVICE_UNAVAILABLE,json!({"error":"unavailable"}));};
    current.clear();state.changed.notify_one();reply(StatusCode::OK,json!({"accepted":true}))
}
/// Hook long-poll for a remote approval. 204 = no decision (Claude Code shows its dialog).
async fn approval(State(state):State<Collector>,headers:HeaderMap,body:Bytes)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    if headers.get("content-type").and_then(|v|v.to_str().ok())!=Some("application/json"){return reply(StatusCode::UNSUPPORTED_MEDIA_TYPE,json!({"error":"unsupported_media_type"}));}
    let now=now_ms();
    let Ok(request)=serde_json::from_slice::<ApprovalBody>(&body)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_request"}));};
    let Ok(event_bytes)=serde_json::to_vec(&request.event)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_request"}));};
    let Ok(event)=Event::parse(&event_bytes,now)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_event"}));};
    if event.kind!="approval_requested"||!matches!(event.provider.as_str(),"claude-code"|"codex"|"cursor"|"qwen-code"|"kiro")||!crate::contract::valid_activity(&request.tool)||!valid_summary(&request.summary){
        return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_request"}));
    }
    let Ok(key)=event.key(&state.device)else{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_event"}));};
    // Sessions started from the phone have no PC dialog: always ask the phone; no answer = deny.
    let managed=state.runner.as_ref().is_some_and(|r|r.is_managed(&event.native_session_hash));
    // Otherwise answer immediately unless the user is away, the relay is reachable and nobody used
    // this PC's keyboard or mouse recently: whoever sits at the PC sees the normal dialog at once.
    if !managed&&(!state.approvals.forwarding(now)||crate::approvals::recently_active()){return StatusCode::NO_CONTENT.into_response();}
    if request.questions.is_some()&&request.tool!="AskUserQuestion"{return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_request"}));}
    let provider=event.provider.clone();
    // Always allow rules chosen on the phone (rules.rs): answer without asking again.
    let workdir={let store=state.store.clone();let k=key.clone();tokio::task::spawn_blocking(move||store.lock().ok().and_then(|s|s.local(&k)).and_then(|l|l.workdir)).await.ok().flatten().map(std::path::PathBuf::from)};
    if request.questions.is_none()&&state.approvals.auto_allowed(&provider,&request.tool,&request.summary,&key,workdir.as_deref()){
        return reply(StatusCode::OK,json!({"behavior":"allow"}));
    }
    let offer=crate::rules::matcher_for(&request.tool,&request.summary).map(|(matcher,label)|crate::rules::Offer{provider:provider.clone(),tool:request.tool.clone(),matcher,label,session_key:key.clone(),project:workdir.clone()});
    let tool=request.tool.clone();
    let requested=if managed{state.approvals.request_forced(key,request.tool,request.summary,request.questions,now)}else{state.approvals.request_with(key,request.tool,request.summary,request.questions,now)};
    if let Some((t,_))=&requested{state.approvals.set_provider(&t.id(),&provider);if let Some(o)=offer{state.approvals.set_offer(&t.id(),o);}}
    let Some((_ticket,rx))=requested else{return if managed{reply(StatusCode::OK,json!({"behavior":"deny"}))}else{StatusCode::NO_CONTENT.into_response()}};
    // Mark the session as waiting so the phone and push show it right away.
    let store=state.store.clone();let device=state.device.clone();let asked=event.clone();
    let _=tokio::task::spawn_blocking(move||store.lock().map_err(|_|anyhow::anyhow!("store_unavailable")).and_then(|mut s|s.ingest(&event,&device,now))).await;
    state.changed.notify_one();
    match tokio::time::timeout(Duration::from_millis(crate::approvals::TTL_MS as u64),rx).await{
        Ok(Ok(answer))=>{
            // Answered on the phone: the session is working again (the allowed tool runs, or the agent
            // goes on after a deny), so it no longer shows "Needs you" until its next hook event.
            let at=now_ms().max(now+1);
            let mut working=asked;working.event_id=uuid::Uuid::new_v4().to_string();working.observed_at=at;
            if answer.behavior=="allow"&&crate::contract::valid_activity(&tool){working.kind="tool_activity".into();working.activity=Some(tool.clone());}else{working.kind="turn_started".into();working.activity=None;}
            let store=state.store.clone();let device=state.device.clone();
            let _=tokio::task::spawn_blocking(move||store.lock().map_err(|_|anyhow::anyhow!("store_unavailable")).and_then(|mut s|s.ingest(&working,&device,at))).await;
            state.changed.notify_one();
            let mut body=json!({"behavior":answer.behavior});
            if let Some(a)=answer.answers{body["answers"]=a;}
            reply(StatusCode::OK,body)
        }
        _=>{state.changed.notify_one();if managed{reply(StatusCode::OK,json!({"behavior":"deny_timeout"}))}else{StatusCode::NO_CONTENT.into_response()}}
    }
    // `_ticket` drops here and removes the prompt from the next heartbeat.
}
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovalBody{event:Value,tool:String,summary:String,#[serde(default)]questions:Option<Value>}
fn valid_summary(s:&str)->bool{s.encode_utf16().count()<=300&&!s.chars().any(char::is_control)}
async fn away_get(State(state):State<Collector>,headers:HeaderMap)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    reply(StatusCode::OK,json!({"away":state.approvals.away(),"forwarding":state.approvals.forwarding(now_ms())&&!crate::approvals::recently_active(),"idleSeconds":crate::approvals::idle_ms().map(|v|v/1000)}))
}
/// The desktop app can only turn "away" off (the user is at this PC); turning it on happens on the phone.
async fn away_put(State(state):State<Collector>,headers:HeaderMap,body:Bytes)->Response{
    if let Err(code)=authorized(&headers,&state.token){return reply(code,json!({"error":"unauthorized"}));}
    if serde_json::from_slice::<Value>(&body).ok()!=Some(json!({"on":false})){return reply(StatusCode::BAD_REQUEST,json!({"error":"invalid_request"}));}
    state.approvals.set_local(false,now_ms());state.changed.notify_one();
    reply(StatusCode::OK,json!({"away":false}))
}
pub fn router(state:Collector)->Router{
    let quick=Router::new().route("/v1/observe",post(observe)).route("/v1/status",get(status)).route("/v1/usage",post(share_usage).delete(clear_usage)).route("/v1/away",get(away_get).put(away_put))
        .layer(TimeoutLayer::with_status_code(StatusCode::REQUEST_TIMEOUT,Duration::from_secs(3)));
    // Long-poll: bounded by approvals::TTL_MS inside the handler, not by the 3 s layer.
    // Questions with options can exceed 4 KB; still bounded.
    let waiting=Router::new().route("/v1/approvals",post(approval)).layer(DefaultBodyLimit::max(16384));
    quick.layer(DefaultBodyLimit::max(4096)).merge(waiting).with_state(state)
}
