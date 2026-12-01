//! `pygg-sync ssh-proof <nonce> <fingerprint>`: proves, over an SSH session the phone opened,
//! that this host is the PC the phone paired with (docs/ssh/02-adr-host-pc-binding.md).
//!
//! The phone sends a fresh 32-byte nonce and the SHA-256 fingerprint of the SSH host key it
//! checked. This signs
//! `frame("pygg-sync ssh-host-proof v1", [device-id(16), nonce(32), fingerprint, relay origin])`
//! with the PC's Ed25519 key, which the phone pinned from the pairing QR. Fixed label, fixed
//! fields, strict input: it is not a general signing service. Nothing is created: a PC that is
//! not set up, not connected to a relay or whose vault is locked says so and signs nothing.
use anyhow::{Context,Result,bail};
use serde_json::{json,Value};

pub const LABEL:&str="pygg-sync ssh-host-proof v1";

/// 64 lowercase hex characters (32 bytes), from the phone's CSPRNG.
pub fn parse_nonce(s:&str)->Option<[u8;32]>{
    if s.len()!=64||!s.bytes().all(|b|b.is_ascii_digit()||(b'a'..=b'f').contains(&b)){return None;}
    let v=crate::trust::hex(s)?;v.try_into().ok()
}
/// OpenSSH style `SHA256:` + 43 base64 characters (no padding).
pub fn valid_fingerprint(s:&str)->bool{
    s.len()==50&&s.starts_with("SHA256:")&&s[7..].bytes().all(|b|b.is_ascii_alphanumeric()||b==b'+'||b==b'/')
}
fn device16(id:&str)->Option<[u8;16]>{uuid::Uuid::parse_str(id).ok().filter(|u|u.hyphenated().to_string()==id).map(|u|*u.as_bytes())}

pub fn message(device:&str,nonce:&[u8;32],fingerprint:&str,origin:&str)->Option<Vec<u8>>{
    if !valid_fingerprint(fingerprint)||origin.is_empty()||origin.len()>512{return None;}
    let d=device16(device)?;
    Some(pygg_sync_e2ee::frame(LABEL,&[&d,nonce,fingerprint.as_bytes(),origin.as_bytes()]))
}

fn b64(d:&[u8])->String{use base64::Engine;base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(d)}

/// The signed answer for the phone.
pub fn prove_with(keys:&pygg_sync_e2ee::Keys,device:&str,origin:&str,nonce:&[u8;32],fingerprint:&str)->Result<Value>{
    let msg=message(device,nonce,fingerprint,origin).context("bad proof input")?;
    // `key` is public and for diagnostics only: the phone checks against the key it pinned
    // from the pairing QR, never against this.
    Ok(json!({"ok":true,"device":device,"origin":origin,"signature":b64(&keys.sign(&msg)),"key":crate::trust::to_hex(&keys.public().ed25519)}))
}

/// Reads (never creates) this install's id, relay connection and keys, then signs.
pub fn prove(nonce:&str,fingerprint:&str)->Result<Value>{
    let Some(nonce)=parse_nonce(nonce)else{bail!("bad_input: nonce must be 64 hex characters")};
    if !valid_fingerprint(fingerprint){bail!("bad_input: fingerprint must look like SHA256:<43 base64 characters>");}
    let dir=crate::local::directory()?;
    let device=std::fs::read_to_string(dir.join("device-id")).ok().map(|s|s.trim().to_string()).filter(|s|device16(s).is_some());
    let Some(device)=device else{bail!("not_set_up: Pygg Sync has not been set up for this user on this host")};
    let connection=match pygg_sync_vault::connection(){Ok(c)=>c,Err(_)=>bail!("vault_unavailable: the credential store cannot be read from this session")};
    let Some(connection)=connection else{bail!("not_connected: this PC is not connected to a relay")};
    let keys=match pygg_sync_vault::e2ee_secret("keys"){Ok(Some(k))=>k,Ok(None)=>bail!("not_paired: this PC has no pairing keys yet"),Err(_)=>bail!("vault_unavailable: the credential store cannot be read from this session")};
    let keys=pygg_sync_e2ee::Keys::from_bytes(&crate::trust::hex(&keys).context("vault keys")?).map_err(|_|anyhow::anyhow!("vault keys"))?;
    prove_with(&keys,&device,&connection.origin,&nonce,fingerprint)
}

#[cfg(test)]
mod tests{
    use super::*;
    const DEV:&str="0b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10";
    const FP:&str="SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s";

    #[test]fn strict_inputs(){
        assert!(parse_nonce(&"ab".repeat(32)).is_some());
        for bad in ["",&"AB".repeat(32),&"ab".repeat(31),&format!("{} ",&"ab".repeat(32)),&"zz".repeat(32)]{assert!(parse_nonce(bad).is_none(),"{bad}");}
        assert!(valid_fingerprint(FP));
        for bad in ["SHA256:short","MD5:aa:bb","SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s;id","sha256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s"]{assert!(!valid_fingerprint(bad),"{bad}");}
    }
    #[test]fn signature_verifies_and_binds_every_field(){
        let keys=pygg_sync_e2ee::Keys::generate();let pubk=keys.public().ed25519;
        let nonce=[7u8;32];let origin="https://relay.example.com";
        let v=prove_with(&keys,DEV,origin,&nonce,FP).unwrap();
        use base64::Engine;let sig=base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(v["signature"].as_str().unwrap()).unwrap();
        assert!(pygg_sync_e2ee::verify(&pubk,&message(DEV,&nonce,FP,origin).unwrap(),&sig).is_ok());
        // Any other nonce, host key, relay or device: the signature does not carry over.
        assert!(pygg_sync_e2ee::verify(&pubk,&message(DEV,&[8u8;32],FP,origin).unwrap(),&sig).is_err());
        assert!(pygg_sync_e2ee::verify(&pubk,&message(DEV,&nonce,"SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU",origin).unwrap(),&sig).is_err());
        assert!(pygg_sync_e2ee::verify(&pubk,&message(DEV,&nonce,FP,"https://other.example").unwrap(),&sig).is_err());
        assert!(pygg_sync_e2ee::verify(&pubk,&message("1b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10",&nonce,FP,origin).unwrap(),&sig).is_err());
    }
    #[test]fn known_vector_for_the_phone(){
        // Pins the byte layout the Dart side rebuilds (test/ssh/host_link_test.dart).
        let m=message(DEV,&[1u8;32],FP,"https://r.example").unwrap();
        assert_eq!(crate::trust::to_hex(&pygg_sync_e2ee::sha256(&m)),KNOWN_SHA);
    }
    const KNOWN_SHA:&str="00330b190aa516ac77f7e3efc52915a6fe1317ccf6f79dc873f2a485b103c865";
}
