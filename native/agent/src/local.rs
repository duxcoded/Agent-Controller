use anyhow::{Context,Result,ensure};
use rusqlite::Connection;
use std::{fs::{self,OpenOptions},io::{Read,Write},path::{Path,PathBuf},time::Duration};
use uuid::Uuid;
use crate::contract::canonical_uuid;

pub fn directory()->Result<PathBuf>{
    let path=dirs::home_dir().context("home directory unavailable")?.join(".pygg-sync");
    if !path.exists(){
        let mut builder=fs::DirBuilder::new();builder.recursive(true);
        #[cfg(unix)]{use std::os::unix::fs::DirBuilderExt;builder.mode(0o700);}
        builder.create(&path)?;
    }
    let metadata=fs::symlink_metadata(&path)?;
    ensure!(metadata.is_dir()&&!metadata.file_type().is_symlink(),"unsafe local directory");
    Ok(path)
}
pub fn device_id(dir:&Path)->Result<String>{
    let path=dir.join("device-id");
    if !path.exists(){
        let mut options=OpenOptions::new();options.write(true).create_new(true);
        #[cfg(unix)]{use std::os::unix::fs::OpenOptionsExt;options.mode(0o600);}
        match options.open(&path){
            Ok(mut f)=>{f.write_all(Uuid::new_v4().to_string().as_bytes())?;f.sync_all()?;},
            Err(e) if e.kind()==std::io::ErrorKind::AlreadyExists=>{},
            Err(e)=>return Err(e.into()),
        }
    }
    ensure!(fs::symlink_metadata(&path)?.is_file(),"invalid device identity file");
    let mut value=String::new();
    fs::File::open(path)?.take(128).read_to_string(&mut value)?;
    let value=value.trim().to_ascii_lowercase();
    ensure!(canonical_uuid(&value),"invalid device identity; do not replace automatically");
    Ok(value)
}
// Same SQLite write lock as Node reference. Never run both writers concurrently.
pub fn acquire_lock(dir:&Path)->Result<Connection>{
    let db=Connection::open(dir.join("agent-instance.sqlite"))?;
    db.busy_timeout(Duration::ZERO)?;
    db.execute_batch("BEGIN IMMEDIATE").context("another Desktop Agent may be running")?;
    Ok(db)
}
pub fn device_name()->String{
    let raw=hostname::get().ok().and_then(|s|s.into_string().ok()).unwrap_or_else(||"Desktop".into());
    let mut out=String::new();
    for c in raw.chars().filter(|c|!c.is_control()){
        if out.encode_utf16().count()+c.len_utf16()>100{break;}out.push(c);
    }
    if out.trim().is_empty(){"Desktop".into()}else{out}
}
pub fn platform()->&'static str{
    if cfg!(target_os="windows"){"win32"}else if cfg!(target_os="macos"){"darwin"}else{"linux"}
}
pub fn token(name:&str)->Result<String>{
    let value=std::env::var(name).with_context(||format!("set {name}"))?;
    ensure!((32..=512).contains(&value.len())&&value.bytes().all(|b|b.is_ascii_graphic()),"invalid token format");
    Ok(value)
}
