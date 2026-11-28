//! One-time PC connection codes.
//!
//! Code format (issued by `npm run pairing:admin -- device <origin>` on the relay host):
//! `pygg-sync:1:<base64url(JSON)>` or the same JSON from a QR code:
//! `{"version":1,"kind":"device","origin":"https://…","code":"<64 hex>"}`.
//! The code is exchanged once at `POST /v1/devices/claim {code, deviceId}` for a device-write
//! token that is stored only in the OS credential vault.
use anyhow::{Context,Result,ensure};
use serde::Deserialize;
use serde_json::json;

#[derive(Debug,Clone,PartialEq,Eq)]
pub struct Code{pub origin:String,pub code:String}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Payload{version:u8,kind:String,origin:String,code:String}

fn b64url(input:&str)->Result<Vec<u8>>{
    let mut out=Vec::with_capacity(input.len()*3/4);let (mut acc,mut bits)=(0u32,0u32);
    for c in input.trim_end_matches('=').bytes(){
        let v=match c{b'A'..=b'Z'=>c-b'A',b'a'..=b'z'=>c-b'a'+26,b'0'..=b'9'=>c-b'0'+52,b'-'|b'+'=>62,b'_'|b'/'=>63,_=>anyhow::bail!("invalid connection code")} as u32;
        acc=(acc<<6)|v;bits+=6;
        if bits>=8{bits-=8;out.push((acc>>bits) as u8);acc&=(1<<bits)-1;}
    }
    Ok(out)
}
/// Parse a pasted connection code or scanned QR JSON. Never logs or echoes the secret.
pub fn parse(input:&str)->Result<Code>{
    let text=input.trim();
    ensure!(!text.is_empty()&&text.len()<=2048,"invalid connection code");
    let json=if let Some(rest)=text.strip_prefix("pygg-sync:1:"){b64url(rest)?}else{text.as_bytes().to_vec()};
    let p:Payload=serde_json::from_slice(&json).context("invalid connection code")?;
    ensure!(p.version==1&&p.kind=="device","this is not a PC connection code");
    ensure!(p.code.len()==64&&p.code.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)),"invalid connection code");
    crate::relay::remote_endpoint(&p.origin).context("relay must be an HTTPS origin")?;
    Ok(Code{origin:p.origin,code:p.code})
}
/// Exchange the code for a device token and store it in the OS vault.
pub async fn claim(code:&Code,device_id:&str)->Result<String>{
    let mut url=reqwest::Url::parse(&code.origin)?;url.set_path("/v1/devices/claim");
    let response=crate::relay::client()?.post(url).json(&json!({"code":code.code,"deviceId":device_id})).send().await
        .context("relay unreachable")?;
    match response.status().as_u16(){
        200=>{}
        401=>anyhow::bail!("code is invalid, already used or expired; ask for a new one"),
        409=>anyhow::bail!("this PC is already connected to that relay"),
        429=>anyhow::bail!("too many attempts; wait a minute"),
        404=>anyhow::bail!("relay does not support PC connection codes yet"),
        s=>anyhow::bail!("relay refused the code (HTTP {s})"),
    }
    #[derive(Deserialize)]
    #[serde(rename_all="camelCase")]
    struct Grant{token:String,device_id:String,scope:String}
    let bytes=response.bytes().await?;ensure!(bytes.len()<=4096,"unexpected relay response");
    let g:Grant=serde_json::from_slice(&bytes).context("unexpected relay response")?;
    ensure!(g.scope=="device"&&g.device_id==device_id&&pygg_sync_vault::valid_token(&g.token),"unexpected relay response");
    pygg_sync_vault::save(&pygg_sync_vault::Connection{origin:code.origin.clone(),token:g.token,device_id:Some(device_id.to_string())})?;
    Ok(code.origin.clone())
}
