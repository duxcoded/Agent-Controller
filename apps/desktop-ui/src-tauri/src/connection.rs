use serde_json::{json,Value};
use pygg_sync_agent::relay;
use pygg_sync_vault::{self as vault,Connection};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Input{pub origin:String,pub token:String}
pub fn status()->Result<Value,String>{
    let value=vault::connection().map_err(|_|"OS credential store unavailable")?;
    Ok(json!({"supported":vault::supported(),"configured":value.is_some(),"origin":value.map(|c|c.origin)}))
}
pub fn save(input:Input)->Result<Value,String>{
    let origin=input.origin.trim();
    relay::remote_endpoint(origin).map_err(|_|"Enter a trusted HTTPS origin")?;
    if !vault::valid_token(&input.token){return Err("Device token must be 64 lowercase hex characters".into());}
    vault::save(&Connection{origin:origin.into(),token:input.token,device_id:None}).map_err(|_|"Credential store write failed. Check Windows Credential Manager.")?;
    status()
}
