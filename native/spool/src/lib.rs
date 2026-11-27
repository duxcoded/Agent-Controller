use anyhow::{Result,ensure};
use hmac::{Hmac,Mac};
use sha2::Sha256;
use rusqlite::{Connection,OptionalExtension,params,TransactionBehavior};
use serde_json::Value;
use std::{path::{Path,PathBuf},time::Duration,fs};
type Signer=Hmac<Sha256>;
pub const TTL:i64=120000;
const MAX_ROWS:i64=512;
const MAX_PAYLOAD:usize=4096;

fn signer(token:&str,payload:&str)->Signer{
    let mut mac=Signer::new_from_slice(token.as_bytes()).expect("HMAC accepts any key length");
    mac.update(b"pygg-sync-spool-v1\0");mac.update(payload.as_bytes());mac
}
fn sign(token:&str,payload:&str)->String{format!("{:x}",signer(token,payload).finalize().into_bytes())}
fn valid_signature(token:&str,payload:&str,signature:&str)->bool{
    if signature.len()!=64||!signature.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)){return false;}
    let mut bytes=[0u8;32];
    for (i,byte) in bytes.iter_mut().enumerate(){let Ok(v)=u8::from_str_radix(&signature[i*2..i*2+2],16)else{return false;};*byte=v;}
    signer(token,payload).verify_slice(&bytes).is_ok()
}
fn metadata(payload:&str,now:i64)->Result<(String,i64)>{
    ensure!(payload.len()<=MAX_PAYLOAD,"oversize");
    let v:Value=serde_json::from_str(payload)?;
    let obj=v.as_object().ok_or_else(||anyhow::anyhow!("invalid observation"))?;
    let keys=["version","eventId","provider","host","nativeSessionHash","kind","observedAt","nativeTurnHash"];
    ensure!(obj.keys().all(|k|keys.contains(&k.as_str()))&&obj.len()>=7,"unexpected metadata field");
    ensure!(v["version"].as_u64()==Some(1),"invalid version");
    let id=v["eventId"].as_str().ok_or_else(||anyhow::anyhow!("missing id"))?;
    ensure!(uuid::Uuid::parse_str(id).is_ok_and(|u|u.to_string()==id),"invalid id");
    let at=v["observedAt"].as_i64().ok_or_else(||anyhow::anyhow!("missing timestamp"))?;
    ensure!(at>=0&&at<=now+30000&&now.saturating_sub(at)<TTL,"expired observation");
    for field in ["provider","host","kind"]{
        ensure!(v[field].as_str().is_some_and(|s|!s.is_empty()&&s.len()<=48&&s.bytes().all(|b|b.is_ascii_lowercase()||b.is_ascii_digit()||b==b'-'||b==b'_')),"invalid metadata");
    }
    let hash=|s:&str|s.len()==64&&s.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b));
    ensure!(v["nativeSessionHash"].as_str().is_some_and(hash),"invalid session hash");
    if let Some(turn)=v.get("nativeTurnHash"){ensure!(turn.as_str().is_some_and(hash),"invalid turn hash");}
    Ok((id.into(),at))
}
pub fn path()->Result<PathBuf>{
    let dir=dirs::home_dir().ok_or_else(||anyhow::anyhow!("home unavailable"))?.join(".pygg-sync");
    let mut builder=fs::DirBuilder::new();builder.recursive(true);
    #[cfg(unix)]{use std::os::unix::fs::DirBuilderExt;builder.mode(0o700);}
    if !dir.exists(){builder.create(&dir)?;}
    let info=fs::symlink_metadata(&dir)?;
    ensure!(info.is_dir()&&!info.file_type().is_symlink(),"unsafe directory");
    Ok(dir.join("hook-spool.sqlite"))
}
#[derive(Debug)]
pub struct Pending{pub id:String,pub observed_at:i64,pub payload:String,mac:String}
#[derive(Default,Debug)]
pub struct Batch{pub entries:Vec<Pending>,pub discarded:usize}
pub struct Spool{db:Connection,token:String}
impl Spool{
    pub fn open(path:&Path,token:&str,busy:Duration)->Result<Self>{
        ensure!(token.len()>=32&&token.len()<=512,"invalid spool token");
        let db=Connection::open(path)?;db.busy_timeout(busy)?;
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS pending_hooks(event_id TEXT PRIMARY KEY,observed_at INTEGER NOT NULL,payload TEXT NOT NULL,mac TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS pending_hooks_age ON pending_hooks(observed_at,event_id);")?;
        Ok(Self{db,token:token.into()})
    }
    pub fn enqueue(&mut self,payload:&str,now:i64)->Result<&'static str>{
        let (id,at)=metadata(payload,now)?;
        let tx=self.db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute("DELETE FROM pending_hooks WHERE observed_at<=?",[now-TTL])?;
        let previous:Option<(String,String)>=tx.query_row("SELECT payload,mac FROM pending_hooks WHERE event_id=?",[&id],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        let result=if let Some((old,mac))=previous{
            if old==payload&&valid_signature(&self.token,&old,&mac){"duplicate"}else{"conflict"}
        }else{
            let count:i64=tx.query_row("SELECT count(*) FROM pending_hooks",[],|r|r.get(0))?;
            if count>=MAX_ROWS{"full"}else{
                tx.execute("INSERT INTO pending_hooks VALUES(?,?,?,?)",params![id,at,payload,sign(&self.token,payload)])?;"queued"
            }
        };
        tx.commit()?;Ok(result)
    }
    pub fn batch(&self,now:i64,limit:usize)->Result<Batch>{
        ensure!((1..=128).contains(&limit),"invalid batch limit");
        let discarded=self.db.execute("DELETE FROM pending_hooks WHERE observed_at<=?",[now-TTL])?;
        let mut stmt=self.db.prepare("SELECT event_id,observed_at,payload,mac FROM pending_hooks ORDER BY observed_at,event_id LIMIT ?")?;
        let rows=stmt.query_map([limit as i64],|r|Ok(Pending{id:r.get(0)?,observed_at:r.get(1)?,payload:r.get(2)?,mac:r.get(3)?}))?.collect::<rusqlite::Result<Vec<_>>>()?;
        let mut batch=Batch{entries:vec![],discarded};
        for row in rows{
            let valid=row.payload.len()<=MAX_PAYLOAD&&valid_signature(&self.token,&row.payload,&row.mac)&&metadata(&row.payload,now).is_ok_and(|(id,at)|id==row.id&&at==row.observed_at);
            if valid{batch.entries.push(row);}else{self.ack(&row)?;batch.discarded+=1;}
        }
        Ok(batch)
    }
    pub fn ack(&self,row:&Pending)->Result<()>{
        self.db.execute("DELETE FROM pending_hooks WHERE event_id=? AND mac=?",params![row.id,row.mac])?;Ok(())
    }
}
