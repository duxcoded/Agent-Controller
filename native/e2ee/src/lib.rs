//! Pygg Sync end-to-end encryption core (docs/51-e2ee-design.md, step 1).
//!
//! - [`frame`]: the only byte encoding that is ever signed, MACed or used as AAD/info:
//!   a label followed by length-prefixed fields. No JSON, so Rust, Dart and JS agree.
//! - [`hpke`]: RFC 9180 base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, AES-128-GCM
//!   (suite 0x0020/0x0001/0x0001), single-shot seal/open.
//! - [`Signer`] / [`verify`]: Ed25519.
//! - [`pair_mac`]: HMAC-SHA256 keyed from the QR secret.
//! - [`seal_box`] / [`open_box`]: AES-128-GCM under an epoch content key, nonce from (epoch, seq).
//! - [`fingerprint`]: what users compare on both screens.
//!
//! Errors never say which check failed beyond a coarse kind, and secrets are zeroized on drop.
use aes_gcm::{aead::{Aead,KeyInit,Payload},Aes128Gcm,Nonce};
use hkdf::Hkdf;
use hmac::{Hmac,Mac};
use rand_core::{OsRng,RngCore};
use sha2::{Digest,Sha256};
use zeroize::Zeroizing;

#[derive(Debug,thiserror::Error,PartialEq,Eq)]
pub enum Error{
    #[error("invalid key")] Key,
    #[error("decryption failed")] Open,
    #[error("signature invalid")] Signature,
    #[error("invalid input")] Input,
}
pub type Result<T>=std::result::Result<T,Error>;

/// `u32be(len(label)) | label | for each field: u32be(len) | bytes`.
/// Labels are fixed strings such as `"pygg-sync cmd-sig v1"`.
pub fn frame(label:&str,fields:&[&[u8]])->Vec<u8>{
    let mut out=Vec::with_capacity(4+label.len()+fields.iter().map(|f|4+f.len()).sum::<usize>());
    for part in std::iter::once(label.as_bytes()).chain(fields.iter().copied()){
        out.extend_from_slice(&u32::try_from(part.len()).expect("field under 4 GiB").to_be_bytes());
        out.extend_from_slice(part);
    }
    out
}
pub fn sha256(data:&[u8])->[u8;32]{Sha256::digest(data).into()}

pub mod hpke{
    //! RFC 9180 §4–§5, base mode only. Names follow the RFC.
    use super::*;
    pub const KEM_ID:u16=0x0020;pub const KDF_ID:u16=0x0001;pub const AEAD_ID:u16=0x0001;
    pub const N_ENC:usize=32;const N_K:usize=16;const N_N:usize=12;const N_SECRET:usize=32;
    fn kem_suite()->Vec<u8>{[b"KEM".as_slice(),&KEM_ID.to_be_bytes()].concat()}
    fn hpke_suite()->Vec<u8>{[b"HPKE".as_slice(),&KEM_ID.to_be_bytes(),&KDF_ID.to_be_bytes(),&AEAD_ID.to_be_bytes()].concat()}
    fn labeled_extract(suite:&[u8],salt:&[u8],label:&[u8],ikm:&[u8])->Zeroizing<[u8;32]>{
        let input=Zeroizing::new([b"HPKE-v1".as_slice(),suite,label,ikm].concat());
        let (prk,_)=Hkdf::<Sha256>::extract(Some(salt),&input);
        Zeroizing::new(prk.into())
    }
    fn labeled_expand(suite:&[u8],prk:&[u8],label:&[u8],info:&[u8],len:usize)->Zeroizing<Vec<u8>>{
        let l=u16::try_from(len).expect("short output");
        let labeled=[l.to_be_bytes().as_slice(),b"HPKE-v1",suite,label,info].concat();
        let mut out=Zeroizing::new(vec![0u8;len]);
        Hkdf::<Sha256>::from_prk(prk).expect("32-byte PRK").expand(&labeled,&mut out).expect("length within limit");
        out
    }
    /// RFC 9180 §7.1.3 for X25519: deterministic key pair from input keying material.
    pub fn derive_key_pair(ikm:&[u8])->(x25519_dalek::StaticSecret,x25519_dalek::PublicKey){
        let s=kem_suite();
        let prk=labeled_extract(&s,b"",b"dkp_prk",ikm);
        let sk=labeled_expand(&s,&prk[..],b"sk",b"",32);
        let mut bytes=[0u8;32];bytes.copy_from_slice(&sk);
        let secret=x25519_dalek::StaticSecret::from(bytes);
        let public=x25519_dalek::PublicKey::from(&secret);
        (secret,public)
    }
    fn extract_and_expand(dh:&[u8],kem_context:&[u8])->Zeroizing<Vec<u8>>{
        let s=kem_suite();
        let prk=labeled_extract(&s,b"",b"eae_prk",dh);
        labeled_expand(&s,&prk[..],b"shared_secret",kem_context,N_SECRET)
    }
    fn dh(sk:&x25519_dalek::StaticSecret,pk:&x25519_dalek::PublicKey)->Result<Zeroizing<[u8;32]>>{
        let shared=sk.diffie_hellman(pk);
        // All-zero output means a low-order public key (RFC 9180 §7.1.4).
        if !shared.was_contributory(){return Err(Error::Key);}
        Ok(Zeroizing::new(*shared.as_bytes()))
    }
    /// Key and base nonce for mode_base with no PSK (§5.1).
    pub struct Context{pub key:Zeroizing<Vec<u8>>,pub base_nonce:Zeroizing<Vec<u8>>,pub exporter_secret:Zeroizing<Vec<u8>>}
    pub fn key_schedule(shared_secret:&[u8],info:&[u8])->Context{
        let s=hpke_suite();
        let psk_id_hash=labeled_extract(&s,b"",b"psk_id_hash",b"");
        let info_hash=labeled_extract(&s,b"",b"info_hash",info);
        let context=[[0u8].as_slice(),&psk_id_hash[..],&info_hash[..]].concat();
        let secret=labeled_extract(&s,shared_secret,b"secret",b"");
        Context{
            key:labeled_expand(&s,&secret[..],b"key",&context,N_K),
            base_nonce:labeled_expand(&s,&secret[..],b"base_nonce",&context,N_N),
            exporter_secret:labeled_expand(&s,&secret[..],b"exp",&context,32),
        }
    }
    impl Context{
        fn nonce(&self,seq:u64)->[u8;N_N]{
            let mut n=[0u8;N_N];n.copy_from_slice(&self.base_nonce);
            for (i,b) in seq.to_be_bytes().iter().enumerate(){n[N_N-8+i]^=b;}
            n
        }
        pub fn seal(&self,seq:u64,aad:&[u8],pt:&[u8])->Vec<u8>{
            Aes128Gcm::new_from_slice(&self.key).expect("16-byte key")
                .encrypt(Nonce::from_slice(&self.nonce(seq)),Payload{msg:pt,aad}).expect("AES-GCM seal")
        }
        pub fn open(&self,seq:u64,aad:&[u8],ct:&[u8])->Result<Vec<u8>>{
            Aes128Gcm::new_from_slice(&self.key).expect("16-byte key")
                .decrypt(Nonce::from_slice(&self.nonce(seq)),Payload{msg:ct,aad}).map_err(|_|Error::Open)
        }
        /// §5.3 secret export.
        pub fn export(&self,exporter_context:&[u8],len:usize)->Zeroizing<Vec<u8>>{
            labeled_expand(&hpke_suite(),&self.exporter_secret,b"sec",exporter_context,len)
        }
    }
    pub fn public_key(bytes:&[u8;32])->x25519_dalek::PublicKey{x25519_dalek::PublicKey::from(*bytes)}
    /// Encap with a given ephemeral key (tests use the RFC vector's ikmE).
    pub fn setup_base_s_with(pk_r:&x25519_dalek::PublicKey,info:&[u8],sk_e:&x25519_dalek::StaticSecret)->Result<([u8;N_ENC],Context,Zeroizing<Vec<u8>>)>{
        let pk_e=x25519_dalek::PublicKey::from(sk_e);
        let dh=dh(sk_e,pk_r)?;
        let enc=*pk_e.as_bytes();
        let kem_context=[enc.as_slice(),pk_r.as_bytes()].concat();
        let shared=extract_and_expand(&dh[..],&kem_context);
        Ok((enc,key_schedule(&shared,info),shared))
    }
    pub fn setup_base_r(enc:&[u8],sk_r:&x25519_dalek::StaticSecret,info:&[u8])->Result<Context>{
        let enc:[u8;N_ENC]=enc.try_into().map_err(|_|Error::Input)?;
        let pk_e=x25519_dalek::PublicKey::from(enc);
        let dh=dh(sk_r,&pk_e)?;
        let pk_r=x25519_dalek::PublicKey::from(sk_r);
        let kem_context=[enc.as_slice(),pk_r.as_bytes()].concat();
        Ok(key_schedule(&extract_and_expand(&dh[..],&kem_context),info))
    }
    /// Single-shot seal: returns `enc | ciphertext`.
    pub fn seal(pk_r:&[u8;32],info:&[u8],aad:&[u8],pt:&[u8])->Result<Vec<u8>>{
        let sk_e=x25519_dalek::StaticSecret::random_from_rng(OsRng);
        let (enc,ctx,_)=setup_base_s_with(&x25519_dalek::PublicKey::from(*pk_r),info,&sk_e)?;
        Ok([enc.as_slice(),&ctx.seal(0,aad,pt)].concat())
    }
    /// Single-shot open of `enc | ciphertext`.
    pub fn open(sk_r:&x25519_dalek::StaticSecret,info:&[u8],aad:&[u8],sealed:&[u8])->Result<Vec<u8>>{
        if sealed.len()<N_ENC+16{return Err(Error::Input);}
        let (enc,ct)=sealed.split_at(N_ENC);
        setup_base_r(enc,sk_r,info)?.open(0,aad,ct)
    }
}

/// An install's keys: X25519 (receive) and Ed25519 (sign). Kept in the OS vault by the caller.
pub struct Keys{pub x25519:x25519_dalek::StaticSecret,pub ed25519:ed25519_dalek::SigningKey}
#[derive(Clone,Copy,Debug,PartialEq,Eq)]
pub struct PublicKeys{pub x25519:[u8;32],pub ed25519:[u8;32]}
impl Keys{
    pub fn generate()->Self{
        Keys{x25519:x25519_dalek::StaticSecret::random_from_rng(OsRng),ed25519:ed25519_dalek::SigningKey::generate(&mut OsRng)}
    }
    /// 64 bytes: X25519 secret | Ed25519 seed (for the vault).
    pub fn to_bytes(&self)->Zeroizing<[u8;64]>{
        let mut out=Zeroizing::new([0u8;64]);
        out[..32].copy_from_slice(self.x25519.as_bytes());out[32..].copy_from_slice(self.ed25519.as_bytes());out
    }
    pub fn from_bytes(b:&[u8])->Result<Self>{
        if b.len()!=64{return Err(Error::Key);}
        let mut x=[0u8;32];x.copy_from_slice(&b[..32]);let mut e=[0u8;32];e.copy_from_slice(&b[32..]);
        let k=Keys{x25519:x25519_dalek::StaticSecret::from(x),ed25519:ed25519_dalek::SigningKey::from_bytes(&e)};
        zeroize::Zeroize::zeroize(&mut x);zeroize::Zeroize::zeroize(&mut e);Ok(k)
    }
    pub fn public(&self)->PublicKeys{
        PublicKeys{x25519:*x25519_dalek::PublicKey::from(&self.x25519).as_bytes(),ed25519:self.ed25519.verifying_key().to_bytes()}
    }
    pub fn sign(&self,message:&[u8])->[u8;64]{
        use ed25519_dalek::Signer;self.ed25519.sign(message).to_bytes()
    }
    pub fn open(&self,info:&[u8],aad:&[u8],sealed:&[u8])->Result<Vec<u8>>{hpke::open(&self.x25519,info,aad,sealed)}
}
/// Strict Ed25519 verification (rejects non-canonical and small-order keys/signatures).
pub fn verify(public:&[u8;32],message:&[u8],signature:&[u8])->Result<()>{
    let key=ed25519_dalek::VerifyingKey::from_bytes(public).map_err(|_|Error::Key)?;
    if key.is_weak(){return Err(Error::Key);}
    let sig=ed25519_dalek::Signature::from_slice(signature).map_err(|_|Error::Signature)?;
    key.verify_strict(message,&sig).map_err(|_|Error::Signature)
}

/// HMAC-SHA256 over the pairing transcript with a key derived from the QR secret.
pub fn pair_mac(secret:&[u8],transcript:&[u8])->[u8;32]{
    let mut key=Zeroizing::new([0u8;32]);
    Hkdf::<Sha256>::new(None,secret).expand(b"pygg-sync pair v1",&mut key[..]).expect("32 bytes");
    let mut mac=<Hmac<Sha256> as Mac>::new_from_slice(&key[..]).expect("any key length");
    mac.update(transcript);mac.finalize().into_bytes().into()
}
/// Constant-time MAC check.
pub fn pair_mac_ok(secret:&[u8],transcript:&[u8],tag:&[u8])->bool{
    let mut key=Zeroizing::new([0u8;32]);
    Hkdf::<Sha256>::new(None,secret).expand(b"pygg-sync pair v1",&mut key[..]).expect("32 bytes");
    let mut mac=<Hmac<Sha256> as Mac>::new_from_slice(&key[..]).expect("any key length");
    mac.update(transcript);mac.verify_slice(tag).is_ok()
}

/// A fresh random 16-byte epoch content key.
pub fn content_key()->Zeroizing<[u8;16]>{let mut k=Zeroizing::new([0u8;16]);OsRng.fill_bytes(&mut k[..]);k}
/// Box nonce: u32be(epoch low bits) | u64be(seq). Unique while (epoch, seq) never repeats
/// under one content key; the caller keeps both monotonic and starts a new epoch (new key)
/// well before 2^32 boxes.
fn box_nonce(epoch:u64,seq:u64)->[u8;12]{
    let mut n=[0u8;12];n[..4].copy_from_slice(&(epoch as u32).to_be_bytes());n[4..].copy_from_slice(&seq.to_be_bytes());n
}
pub fn seal_box(key:&[u8;16],epoch:u64,seq:u64,aad:&[u8],pt:&[u8])->Vec<u8>{
    Aes128Gcm::new_from_slice(key).expect("16-byte key").encrypt(Nonce::from_slice(&box_nonce(epoch,seq)),Payload{msg:pt,aad}).expect("AES-GCM seal")
}
pub fn open_box(key:&[u8;16],epoch:u64,seq:u64,aad:&[u8],ct:&[u8])->Result<Vec<u8>>{
    Aes128Gcm::new_from_slice(key).expect("16-byte key").decrypt(Nonce::from_slice(&box_nonce(epoch,seq)),Payload{msg:ct,aad}).map_err(|_|Error::Open)
}

/// Pads to a multiple of `bucket` with the ISO/IEC 7816-4 scheme (0x80 then zeros).
pub fn pad(data:&[u8],bucket:usize)->Vec<u8>{
    let mut out=data.to_vec();out.push(0x80);
    while out.len()%bucket!=0{out.push(0);}
    out
}
pub fn unpad(data:&[u8])->Result<&[u8]>{
    let end=data.iter().rposition(|&b|b!=0).ok_or(Error::Input)?;
    if data[end]!=0x80{return Err(Error::Input);}
    Ok(&data[..end])
}

/// What users compare: SHA-256(x25519 | ed25519), first 9 bytes as a number, 4 groups of 5 digits.
pub fn fingerprint(public:&PublicKeys)->String{
    let h=sha256(&[public.x25519.as_slice(),&public.ed25519].concat());
    let mut n=0u128;for b in &h[..9]{n=(n<<8)|u128::from(*b);}
    let digits=format!("{:020}",n%100_000_000_000_000_000_000);
    digits.as_bytes().chunks(5).map(|c|std::str::from_utf8(c).expect("ascii")).collect::<Vec<_>>().join(" ")
}

/// Inverse of [`frame`]: checks the label and returns exactly `count` fields, or an error.
pub fn unframe(label:&str,data:&[u8],count:usize)->Result<Vec<Vec<u8>>>{
    let mut rest=data;let mut parts=Vec::with_capacity(count+1);
    while !rest.is_empty(){
        if rest.len()<4||parts.len()>count{return Err(Error::Input);}
        let len=u32::from_be_bytes(rest[..4].try_into().expect("4 bytes")) as usize;
        rest=&rest[4..];
        if rest.len()<len{return Err(Error::Input);}
        parts.push(rest[..len].to_vec());rest=&rest[len..];
    }
    if parts.len()!=count+1||parts[0]!=label.as_bytes(){return Err(Error::Input);}
    parts.remove(0);Ok(parts)
}

/// HMAC-SHA256 of a framed message (labels keep purposes apart).
pub fn mac(key:&[u8],message:&[u8])->[u8;32]{
    let mut m=<Hmac<Sha256> as Mac>::new_from_slice(key).expect("any key length");m.update(message);m.finalize().into_bytes().into()
}
/// Constant-time [`mac`] check.
pub fn mac_ok(key:&[u8],message:&[u8],tag:&[u8])->bool{
    let mut m=<Hmac<Sha256> as Mac>::new_from_slice(key).expect("any key length");m.update(message);m.verify_slice(tag).is_ok()
}
/// Random bytes from the OS.
pub fn random<const N:usize>()->[u8;N]{let mut b=[0u8;N];OsRng.fill_bytes(&mut b);b}
