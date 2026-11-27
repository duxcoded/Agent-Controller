//! Explicit, reversible installation for two known user-level JSON files.
use anyhow::{Context,Result,ensure};
use serde::{Deserialize,Serialize};
use serde_json::{json,Value};
use std::{fs,io::{Read,Write},path::{Path,PathBuf}};
use crate::{contract::sha,setup};
use uuid::Uuid;

const MAX:usize=1024*1024;
#[derive(Serialize,Deserialize)]
#[serde(deny_unknown_fields)]
struct Record{version:u8,provider:String,id:String,before:String,after:String}
/// User-level hook configuration of each automatic provider (folder in the home directory, file).
pub fn config_file(provider:&str)->Result<(&'static str,&'static str)>{
    Ok(match provider{
        "claude-code"=>(".claude","settings.json"),"cursor"=>(".cursor","hooks.json"),"codex"=>(".codex","hooks.json"),
        "gemini-cli"=>(".gemini","settings.json"),"qwen-code"=>(".qwen","settings.json"),"droid"=>(".factory","settings.json"),"qoder"=>(".qoder","settings.json"),
        _=>anyhow::bail!("manual setup only"),
    })
}
fn target(home:&Path,provider:&str)->Result<PathBuf>{
    let (dir,file)=config_file(provider)?;
    let folder=home.join(dir);
    let meta=fs::symlink_metadata(&folder)?;
    ensure!(meta.is_dir()&&!meta.file_type().is_symlink(),"unsupported config directory");
    let path=folder.join(file);
    ensure!(fs::symlink_metadata(&path)?.is_file(),"existing regular configuration required");
    // Refuse redirected directories and symbolic links.
    ensure!(fs::canonicalize(&path)?==fs::canonicalize(home)?.join(dir).join(file),"redirected configuration");
    Ok(path)
}
fn read(path:&Path)->Result<Vec<u8>>{
    let m=fs::symlink_metadata(path)?;
    ensure!(m.is_file()&&m.len()<=MAX as u64,"unsupported file");
    let mut out=vec![];fs::File::open(path)?.take(MAX as u64+1).read_to_end(&mut out)?;
    ensure!(out.len()<=MAX,"file too large");Ok(out)
}
fn record_path(dir:&Path,provider:&str)->PathBuf{dir.join(format!("managed-{provider}.json"))}
fn backup_path(target:&Path,id:&str)->Result<PathBuf>{
    ensure!(Uuid::parse_str(id).is_ok_and(|v|v.to_string()==id),"invalid backup id");
    Ok(target.parent().context("no parent")?.join(format!(".pygg-sync-{id}.bak")))
}
fn record(dir:&Path,provider:&str)->Result<Option<Record>>{
    let p=record_path(dir,provider);
    match fs::symlink_metadata(&p){
        Err(e) if e.kind()==std::io::ErrorKind::NotFound=>return Ok(None),
        Err(e)=>return Err(e.into()),Ok(_)=>{}
    }
    let r:Record=serde_json::from_slice(&read(&p)?)?;
    ensure!(r.version==1&&r.provider==provider,"invalid ownership record");Ok(Some(r))
}
// JSON duplicate keys are rejected rather than silently dropping user settings.
struct Strict(Value);
impl<'de> Deserialize<'de> for Strict{
    fn deserialize<D:serde::Deserializer<'de>>(d:D)->std::result::Result<Self,D::Error>{
        struct Visitor;
        impl<'de> serde::de::Visitor<'de> for Visitor{
            type Value=Strict;
            fn expecting(&self,f:&mut std::fmt::Formatter)->std::fmt::Result{write!(f,"JSON value with unique keys")}
            fn visit_bool<E:serde::de::Error>(self,v:bool)->std::result::Result<Strict,E>{Ok(Strict(json!(v)))}
            fn visit_i64<E:serde::de::Error>(self,v:i64)->std::result::Result<Strict,E>{Ok(Strict(json!(v)))}
            fn visit_u64<E:serde::de::Error>(self,v:u64)->std::result::Result<Strict,E>{Ok(Strict(json!(v)))}
            fn visit_f64<E:serde::de::Error>(self,v:f64)->std::result::Result<Strict,E>{Ok(Strict(json!(v)))}
            fn visit_str<E:serde::de::Error>(self,v:&str)->std::result::Result<Strict,E>{Ok(Strict(json!(v)))}
            fn visit_unit<E:serde::de::Error>(self)->std::result::Result<Strict,E>{Ok(Strict(Value::Null))}
            fn visit_none<E:serde::de::Error>(self)->std::result::Result<Strict,E>{Ok(Strict(Value::Null))}
            fn visit_seq<A:serde::de::SeqAccess<'de>>(self,mut a:A)->std::result::Result<Strict,A::Error>{
                let mut out=vec![];while let Some(v)=a.next_element::<Strict>()?{out.push(v.0);}Ok(Strict(Value::Array(out)))
            }
            fn visit_map<A:serde::de::MapAccess<'de>>(self,mut a:A)->std::result::Result<Strict,A::Error>{
                let mut out=serde_json::Map::new();while let Some((k,v))=a.next_entry::<String,Strict>()?{
                    if out.insert(k,v.0).is_some(){return Err(serde::de::Error::custom("duplicate key"));}
                }Ok(Strict(Value::Object(out)))
            }
        }
        d.deserialize_any(Visitor)
    }
}
fn merged(raw:&[u8],plan:&Value)->Result<(Value,Vec<u8>)>{
    let text=std::str::from_utf8(raw)?;
    let summary=setup::review(text,plan,"install")?;
    let Strict(mut value)=serde_json::from_str(text.trim_start_matches('\u{feff}'))?;
    let original=value.as_object_mut().context("expected object")?;
    let config=plan["config"].as_object().context("invalid plan")?;
    if let Some(v)=config.get("version"){original.entry("version").or_insert_with(||v.clone());}
    let hooks=original.entry("hooks").or_insert_with(||json!({})).as_object_mut().context("invalid hooks")?;
    for (event,entries) in config["hooks"].as_object().context("invalid plan hooks")?{
        let current=hooks.entry(event.clone()).or_insert_with(||json!([])).as_array_mut().context("invalid event")?;
        for entry in entries.as_array().context("invalid entries")?{if !current.contains(entry){current.push(entry.clone());}}
    }
    let mut output=serde_json::to_vec_pretty(&value)?;output.push(b'\n');ensure!(output.len()<=MAX,"result too large");
    Ok((summary,output))
}
fn write_new(path:&Path,bytes:&[u8])->Result<()>{
    let mut opts=fs::OpenOptions::new();opts.write(true).create_new(true);
    #[cfg(unix)]{use std::os::unix::fs::OpenOptionsExt;opts.mode(0o600);}
    let mut f=opts.open(path)?;f.write_all(bytes)?;f.sync_all()?;Ok(())
}
fn replace(path:&Path,bytes:&[u8],expected:&str)->Result<()>{
    let mut tmp=tempfile::NamedTempFile::new_in(path.parent().context("no parent")?)?;
    #[cfg(unix)]{tmp.as_file().set_permissions(fs::metadata(path)?.permissions())?;}
    tmp.write_all(bytes)?;tmp.as_file().sync_all()?;
    ensure!(sha(&read(path)?)==expected,"configuration changed; review again");
    #[cfg(windows)]{
        use std::os::windows::ffi::OsStrExt;
        let wide=|p:&Path|p.as_os_str().encode_wide().chain(Some(0)).collect::<Vec<u16>>();
        // Close our handle first: ReplaceFileW fails with a sharing violation while the replacement is open.
        // Dropping TempPath on error still deletes the temporary file.
        let tmp=tmp.into_temp_path();
        let old=wide(path);let new=wide(&tmp);
        // ReplaceFileW preserves destination security attributes; no ignore-ACL flags.
        let ok=unsafe{windows_sys::Win32::Storage::FileSystem::ReplaceFileW(old.as_ptr(),new.as_ptr(),std::ptr::null(),0,std::ptr::null_mut(),std::ptr::null_mut())};
        if ok==0{return Err(std::io::Error::last_os_error().into());}
        // Replacement consumed the temp file; do not attempt to delete it again.
        let _=tmp.keep();
    }
    #[cfg(not(windows))]{tmp.persist(path).map_err(|e|e.error)?;let _=fs::File::open(path.parent().unwrap()).and_then(|f|f.sync_all());}
    Ok(())
}
pub fn inspect(home:&Path,dir:&Path,plan:&Value)->Result<Value>{
    let provider=plan["provider"].as_str().context("invalid plan")?;
    let path=target(home,provider)?;
    let raw=read(&path)?;
    let digest=sha(&raw);
    if let Some(r)=record(dir,provider)?{
        let state=if digest==r.after{"installed"}else if digest==r.before{"original"}else{"modified"};
        return Ok(json!({"state":state,"path":path.to_string_lossy(),"digest":digest,"canInstall":false,"canRestore":state=="installed"||state=="original"}));
    }
    let (summary,_)=merged(&raw,plan)?;
    Ok(json!({"state":"unmanaged","path":path.to_string_lossy(),"digest":digest,"canInstall":summary["changed"],"canRestore":false,"changes":summary["changes"]}))
}
pub fn install(home:&Path,dir:&Path,plan:&Value,expected:&str)->Result<Value>{
    let provider=plan["provider"].as_str().context("invalid plan")?;
    let path=target(home,provider)?;
    ensure!(record(dir,provider)?.is_none(),"existing managed installation");
    let raw=read(&path)?;ensure!(sha(&raw)==expected,"configuration changed; review again");
    let (summary,next)=merged(&raw,plan)?;
    ensure!(summary["changed"]==true,"no new entries to install");
    let r=Record{version:1,provider:provider.into(),id:Uuid::new_v4().to_string(),before:expected.into(),after:sha(&next)};
    let backup=backup_path(&path,&r.id)?;
    write_new(&backup,&raw)?;
    // Record intent before replacement. If interrupted, inspect compares both hashes.
    write_new(&record_path(dir,provider),&serde_json::to_vec(&r)?)?;
    if let Err(e)=replace(&path,&next,expected){
        // Replacement did not happen: drop intent record and backup so a retry is not blocked.
        let _=fs::remove_file(record_path(dir,provider));let _=fs::remove_file(&backup);
        return Err(e);
    }
    inspect(home,dir,plan)
}
pub fn restore(home:&Path,dir:&Path,plan:&Value,expected:&str)->Result<Value>{
    let provider=plan["provider"].as_str().context("invalid plan")?;
    let path=target(home,provider)?;
    let r=record(dir,provider)?.context("no owned installation")?;
    let current=sha(&read(&path)?);
    ensure!(current==expected&&(current==r.after||current==r.before),"configuration edited; use manual review");
    let backup=backup_path(&path,&r.id)?;
    let raw=read(&backup)?;ensure!(sha(&raw)==r.before,"backup changed");
    if current==r.after{replace(&path,&raw,&r.after)?;}
    // Remove manifest first only after original contents are restored.
    fs::remove_file(record_path(dir,provider))?;
    let retained=fs::remove_file(&backup).is_err();
    let mut result=inspect(home,dir,plan)?;result["backupRetained"]=json!(retained);Ok(result)
}

// ---------------------------------------------------------------------------------------------
// One-click (semantic) management for Claude Code and Cursor.
//
// Providers rewrite their own settings files (Claude Code reorders keys), so byte-exact ownership
// breaks quickly. Ownership is therefore semantic: any hook entry whose command runs
// `pygg-sync-hook` belongs to Pygg Sync. Install replaces our entries (including legacy/broken
// ones) with the current plan; removal deletes only our entries and keeps every other edit.

/// True when a hook command invokes the Pygg Sync hook executable.
pub fn ours(command:&str)->bool{command.to_ascii_lowercase().contains("pygg-sync-hook")}

fn config_path(home:&Path,provider:&str)->Result<(PathBuf,PathBuf)>{
    let (dir,file)=config_file(provider)?;
    Ok((home.join(dir),home.join(dir).join(file)))
}
/// Remove our entries from a parsed config. Returns how many hook handlers were removed.
pub fn strip_ours(value:&mut Value,provider:&str)->Result<usize>{
    let Some(root)=value.as_object_mut()else{anyhow::bail!("expected JSON object")};
    let Some(hooks)=root.get_mut("hooks")else{return Ok(0)};
    let hooks=hooks.as_object_mut().context("unsupported hooks shape")?;
    let mut removed=0;
    for entries in hooks.values_mut(){
        let Some(list)=entries.as_array_mut()else{continue};
        if matches!(provider,"claude-code"|"codex"|"gemini-cli"|"qwen-code"|"droid"|"qoder"){
            // [{matcher?, hooks:[{type, command}]}] (Codex hooks.json uses the same shape)
            for group in list.iter_mut(){
                if let Some(inner)=group.get_mut("hooks").and_then(Value::as_array_mut){
                    let before=inner.len();
                    inner.retain(|h|!h.get("command").and_then(Value::as_str).is_some_and(ours));
                    removed+=before-inner.len();
                }
            }
            list.retain(|g|g.get("hooks").and_then(Value::as_array).is_none_or(|h|!h.is_empty()));
        }else{
            // [{command}]
            let before=list.len();
            list.retain(|h|!h.get("command").and_then(Value::as_str).is_some_and(ours));
            removed+=before-list.len();
        }
    }
    hooks.retain(|_,v|v.as_array().is_none_or(|a|!a.is_empty()));
    if hooks.is_empty(){root.remove("hooks");}
    Ok(removed)
}
fn parse_strict(raw:&[u8])->Result<Value>{
    let text=std::str::from_utf8(raw)?;
    let Strict(value)=serde_json::from_str(text.trim_start_matches('\u{feff}'))?;
    ensure!(value.is_object(),"expected JSON object");Ok(value)
}
fn count_ours(value:&Value)->usize{
    let mut n=0;
    fn walk(v:&Value,n:&mut usize){
        match v{
            Value::Object(m)=>{if m.get("command").and_then(Value::as_str).is_some_and(ours){*n+=1;}for x in m.values(){walk(x,n);}}
            Value::Array(a)=>for x in a{walk(x,n);},
            _=>{}
        }
    }
    if let Some(h)=value.get("hooks"){walk(h,&mut n);}
    n
}
/// `installed` (exactly the current plan), `outdated` (our entries but different), `not_installed`, or `missing` (no config file).
pub fn semantic_state(home:&Path,plan:&Value)->Result<Value>{
    let provider=plan["provider"].as_str().context("invalid plan")?;
    let (_,path)=config_path(home,provider)?;
    if !path.exists(){return Ok(json!({"state":"not_installed","path":path.to_string_lossy()}));}
    let raw=read(&path)?;
    let value=parse_strict(&raw)?;
    let present=count_ours(&value);
    let state=if present==0{"not_installed"}else{
        let exact=setup::review(std::str::from_utf8(&raw)?,plan,"install")?["changed"]==false;
        let expected=count_ours(&plan["config"]);
        if exact&&present==expected{"installed"}else{"outdated"}
    };
    Ok(json!({"state":state,"path":path.to_string_lossy()}))
}
/// Install or upgrade our hooks for one provider. Idempotent. Creates the config file (`{}`) when the
/// provider directory exists or `create_dir` is set and no config exists yet.
pub fn ensure_installed(home:&Path,dir:&Path,plan:&Value,create_dir:bool)->Result<Value>{
    let provider=plan["provider"].as_str().context("invalid plan")?;
    let (folder,path)=config_path(home,provider)?;
    if !folder.exists(){
        ensure!(create_dir,"provider configuration directory not found");
        fs::create_dir_all(&folder)?;
    }
    let meta=fs::symlink_metadata(&folder)?;
    ensure!(meta.is_dir()&&!meta.file_type().is_symlink(),"unsupported config directory");
    let created=!path.exists();
    if created{write_new(&path,b"{}\n")?;}
    let path=target(home,provider)?;
    let raw=read(&path)?;
    let mut value=parse_strict(&raw)?;
    strip_ours(&mut value,provider)?;
    let mut stripped=serde_json::to_vec_pretty(&value)?;stripped.push(b'\n');
    let (_,next)=merged(&stripped,plan)?;
    if parse_strict(&next)?==parse_strict(&raw)?{
        return Ok(json!({"provider":provider,"state":"installed","changed":false,"path":path.to_string_lossy()}));
    }
    // Keep one local backup of the configuration as it was before Pygg Sync first touched it.
    let backup=path.parent().context("no parent")?.join(".pygg-sync.bak");
    if !backup.exists()&&!created{let _=write_new(&backup,&raw);}
    replace(&path,&next,&sha(&raw))?;
    // Legacy byte-exact ownership records no longer describe the file.
    let _=fs::remove_file(record_path(dir,provider));
    Ok(json!({"provider":provider,"state":"installed","changed":true,"path":path.to_string_lossy()}))
}
/// Edit Claude Code's settings.json atomically (strict parse, one-time backup, sha-checked replace).
/// `f` returns whether it changed anything.
pub fn edit_claude_settings(home:&Path,f:impl FnOnce(&mut serde_json::Map<String,Value>)->Result<bool>)->Result<bool>{
    let path=target(home,"claude-code")?;
    let raw=read(&path)?;
    let mut value=parse_strict(&raw)?;
    let settings=value.as_object_mut().context("expected JSON object")?;
    if !f(settings)?{return Ok(false);}
    let mut next=serde_json::to_vec_pretty(&value)?;next.push(b'\n');ensure!(next.len()<=MAX,"result too large");
    let backup=path.parent().context("no parent")?.join(".pygg-sync.bak");
    if !backup.exists(){let _=write_new(&backup,&raw);}
    replace(&path,&next,&sha(&raw))?;Ok(true)
}
/// Remove only our hook entries; every other setting and user edit stays.
pub fn ensure_removed(home:&Path,dir:&Path,provider:&str)->Result<Value>{
    let (_,path)=config_path(home,provider)?;
    if !path.exists(){return Ok(json!({"provider":provider,"state":"not_installed","changed":false}));}
    let path=target(home,provider)?;
    let raw=read(&path)?;
    let mut value=parse_strict(&raw)?;
    let removed=strip_ours(&mut value,provider)?;
    if removed>0{
        let mut next=serde_json::to_vec_pretty(&value)?;next.push(b'\n');
        replace(&path,&next,&sha(&raw))?;
    }
    let _=fs::remove_file(record_path(dir,provider));
    // Legacy per-install backups (`.pygg-sync-<uuid>.bak`) and the first-touch backup are local
    // copies of user settings; remove them once our entries are gone.
    if let Some(parent)=path.parent(){
        if let Ok(entries)=fs::read_dir(parent){
            for e in entries.flatten(){
                let name=e.file_name().to_string_lossy().into_owned();
                if name.starts_with(".pygg-sync")&&name.ends_with(".bak"){let _=fs::remove_file(e.path());}
            }
        }
    }
    Ok(json!({"provider":provider,"state":"not_installed","changed":removed>0,"removed":removed}))
}
