//! Explicit local Codex App Server probe. No login, prompt, thread or command RPC.
use anyhow::{Context,Result,ensure};
use serde::{Deserialize,Serialize};
use serde_json::{json,Value};
use std::{path::Path,process::Stdio,time::Duration};
use tokio::{io::{AsyncBufRead,AsyncBufReadExt,AsyncReadExt,AsyncWriteExt,BufReader},process::Command,time::timeout};
/// A reading is reported for up to 6 h with its age (Kiro refreshes its own figure rarely).
pub const QUOTA_TTL:i64=6*60*60*1000;
pub const LONG_QUOTA_TTL:i64=7*24*60*60*1000;
pub const QUOTA_PROVIDERS:&[&str]=&["claude-code","codex","cursor","kiro","gemini-cli","qoder","qwen-code","grok","kimi","droid","kilo-code","opencode"];
pub const QUOTA_SLOTS:&[&str]=&["primary","secondary","five_hour","seven_day","daily","weekly","monthly","credits"];
#[derive(Clone,Debug,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Window{
    pub slot:String,pub used_percent:u32,pub window_minutes:Option<u32>,pub resets_at:Option<i64>,
}
#[derive(Clone,Debug,Serialize,Deserialize)]
#[serde(rename_all="camelCase",deny_unknown_fields)]
pub struct Quota{
    pub provider:String,pub observed_at:i64,pub ordinary_usage_allowed:Option<bool>,pub windows:Vec<Window>,
}
impl Quota{
    /// How long a reading is shown: 6 h, or 7 days for monthly/credit figures (Kiro refreshes
    /// its own cache only when the IDE asks; a days-old monthly figure is still useful with its age).
    pub fn ttl(&self)->i64{if !self.windows.is_empty()&&self.windows.iter().all(|w|matches!(w.slot.as_str(),"monthly"|"credits")){LONG_QUOTA_TTL}else{QUOTA_TTL}}
    /// Same rules as the relay (packages/protocol/src/quota.mjs).
    pub fn valid(&self,now:i64)->bool{
        QUOTA_PROVIDERS.contains(&self.provider.as_str())&&
        self.observed_at>=0&&self.observed_at<=now.saturating_add(30_000)&&now.saturating_sub(self.observed_at)<self.ttl()&&
        (1..=4).contains(&self.windows.len())&&self.windows.iter().all(|w|QUOTA_SLOTS.contains(&w.slot.as_str())&&w.used_percent<=1000&&
        w.window_minutes.is_none_or(|v|(1..=525600).contains(&v))&&w.resets_at.is_none_or(|v|(0..=4102444800).contains(&v)))&&
        self.windows.iter().enumerate().all(|(i,w)|self.windows[..i].iter().all(|o|o.slot!=w.slot))
    }
}
pub fn normalize(result:&Value,now:i64)->Result<Quota>{
    // Do not combine other model buckets or assume primary == 5 hours.
    let bucket=if let Some(value)=result.get("rateLimitsByLimitId").and_then(|v|v.get("codex")){value}else{
        let value=result.get("rateLimits").context("no rate limits")?;
        ensure!(value.get("limitId").is_none_or(|v|v.is_null()||v=="codex"),"unexpected quota bucket");
        value
    };
    let mut windows=vec![];
    for slot in ["primary","secondary"]{
        let Some(v)=bucket.get(slot).filter(|v|!v.is_null())else{continue;};
        let used_percent=u32::try_from(v["usedPercent"].as_u64().context("invalid used percent")?)?;
        let window_minutes=match v.get("windowDurationMins"){None|Some(Value::Null)=>None,Some(n)=>Some(u32::try_from(n.as_u64().context("invalid window")?)?)};
        let resets_at=match v.get("resetsAt"){None|Some(Value::Null)=>None,Some(n)=>Some(n.as_i64().context("invalid reset")?)};
        windows.push(Window{slot:slot.into(),used_percent,window_minutes,resets_at});
    }
    let q=Quota{provider:"codex".into(),observed_at:now,ordinary_usage_allowed:result["ordinaryUsageAllowed"].as_bool(),windows};
    ensure!(q.valid(now),"unsupported quota response");Ok(q)
}
async fn write<W:tokio::io::AsyncWrite+Unpin>(writer:&mut W,value:Value)->Result<()>{
    let mut data=serde_json::to_vec(&value)?;data.push(b'\n');writer.write_all(&data).await?;writer.flush().await?;Ok(())
}
async fn response<R:AsyncBufRead+Unpin>(reader:&mut R,id:u64,budget:&mut usize)->Result<Value>{
    for _ in 0..128{
        let mut line=vec![];
        let len=(&mut *reader).take(65537).read_until(b'\n',&mut line).await?;
        ensure!(len>0&&len<=65536&&line.ends_with(b"\n")&&len<=*budget,"invalid RPC framing");
        *budget-=len;
        let v:Value=serde_json::from_slice(&line)?;
        // Never answer provider requests, permission prompts or login actions.
        ensure!(!(v.get("id").is_some()&&v.get("method").is_some()),"unexpected RPC request");
        if v["id"].as_u64()!=Some(id){continue;}
        ensure!(v.get("error").is_none(),"provider rejected read");
        return v.get("result").cloned().context("missing RPC result");
    }
    anyhow::bail!("RPC response unavailable")
}
/// Codex CLI on this PC (PATH, then the per-user installer folder). Windows: codex.exe only.
pub fn find_codex()->Option<std::path::PathBuf>{
    let name=if cfg!(windows){"codex.exe"}else{"codex"};
    let mut paths=std::env::var_os("PATH").map(|s|std::env::split_paths(&s).collect::<Vec<_>>()).unwrap_or_default();
    if let Some(l)=dirs::data_local_dir(){paths.push(l.join("Programs").join("OpenAI").join("Codex").join("bin"));}
    paths.into_iter().filter(|p|p.is_absolute()).map(|p|p.join(name)).find(|p|p.is_file())
}
pub async fn probe(executable:&Path)->Result<Quota>{
    let name=if cfg!(windows){"codex.exe"}else{"codex"};
    ensure!(executable.is_absolute()&&executable.is_file()&&executable.file_name().and_then(|s|s.to_str()).is_some_and(|s|s.eq_ignore_ascii_case(name)),"select installed native Codex executable");
    let mut cmd=Command::new(executable);
    cmd.args(["app-server","--listen","stdio://"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).kill_on_drop(true);
    if let Some(home)=dirs::home_dir(){cmd.current_dir(home);}
    for (key,_) in std::env::vars_os(){if key.to_string_lossy().starts_with("PYGG_SYNC_"){cmd.env_remove(key);}}
    #[cfg(windows)]{cmd.creation_flags(0x08000000);}
    let mut child=cmd.spawn().context("Codex App Server unavailable")?;
    let mut stdin=child.stdin.take().context("stdin unavailable")?;
    let mut stdout=BufReader::new(child.stdout.take().context("stdout unavailable")?);
    let result=timeout(Duration::from_secs(20),async{
        let mut budget=256*1024;
        write(&mut stdin,json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"pygg_sync","version":"0.1.0"},"capabilities":{"explicitGatewayOauth":true}}})).await?;
        response(&mut stdout,1,&mut budget).await?;
        write(&mut stdin,json!({"method":"initialized"})).await?;
        // Newer API guarantees explicit gateway auth. Do not fall back to an
        // older app server that might start automatic browser authorization.
        write(&mut stdin,json!({"id":2,"method":"account/gatewayOAuth/read","params":{}})).await?;
        let gateway=response(&mut stdout,2,&mut budget).await?;
        ensure!(gateway["providerId"]=="openai"&&gateway["required"]==false,"only standard OpenAI account supported");
        write(&mut stdin,json!({"id":3,"method":"account/read","params":{"refreshToken":false}})).await?;
        let account=response(&mut stdout,3,&mut budget).await?;
        ensure!(account["account"]["type"]=="chatgpt","signed-in ChatGPT account required");
        write(&mut stdin,json!({"id":4,"method":"account/rateLimits/read"})).await?;
        normalize(&response(&mut stdout,4,&mut budget).await?,crate::contract::now_ms())
    }).await;
    drop(stdin);
    // Only stop the subprocess created by this explicit probe.
    if timeout(Duration::from_secs(1),child.wait()).await.is_err(){let _=timeout(Duration::from_secs(2),child.kill()).await;}
    result.context("Codex usage read timed out")?
}
pub async fn publish(port:u16,token:&str,quota:Option<&Quota>)->Result<()>{
    ensure!(port!=0&&token.len()>=32&&token.len()<=512&&token.bytes().all(|b|b.is_ascii_graphic()),"invalid local collector");
    let client=reqwest::Client::builder().no_proxy().redirect(reqwest::redirect::Policy::none()).timeout(Duration::from_secs(3)).build()?;
    let url=format!("http://127.0.0.1:{port}/v1/usage");
    let req=match quota{Some(q)=>client.post(url).json(q),None=>client.delete(url)};
    ensure!(req.bearer_auth(token).send().await?.status().is_success(),"collector did not accept quota");Ok(())
}

/// Last readings kept on disk (`<dir>/quota-cache.json`) so an agent restart does not lose them:
/// Codex, for example, is only read again after Codex is used. Readings past their lifetime are
/// dropped on load. Percentages and reset times only; nothing secret.
pub fn load_cache(dir:&Path,now:i64)->std::collections::HashMap<String,Quota>{
    std::fs::read(dir.join("quota-cache.json")).ok().filter(|b|b.len()<=64*1024)
        .and_then(|b|serde_json::from_slice::<Vec<Quota>>(&b).ok()).unwrap_or_default()
        .into_iter().filter(|q|q.valid(now)).map(|q|(q.provider.clone(),q)).collect()
}
pub fn save_cache(dir:&Path,readings:&[Quota]){
    if let Ok(body)=serde_json::to_vec(readings){
        let tmp=dir.join("quota-cache.json.tmp");
        if std::fs::write(&tmp,body).is_ok(){let _=std::fs::rename(&tmp,dir.join("quota-cache.json"));}
    }
}
