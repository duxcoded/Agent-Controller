//! Unlocking the locked PC from the phone (docs/remote-desktop/17, "U2"): the wire formats shared by
//! the SYSTEM service, its lock-screen broker and the user-level helper, plus the helper's client.
//!
//! Every pipe message: length u32 LE (of kind + payload), kind u8, payload.
//!
//! Service pipe [`SERVICE_PIPE`] (helper -> service, one exchange per connection):
//!   helper  1 hello
//!   service 2 challenge: nonce 32, session u32 BE, expires i64 BE (Unix ms)
//!   helper  3 auth: ed25519 signature 64 over [`unlock_message`]
//!   service 4 granted: frames handle u64 LE, input handle u64 LE (the helper's ends of the two broker
//!           pipes, already in the helper), lease ms u32 LE
//!   service 5 denied: reason u8 ([`DENIED_NOT_ALLOWED`], ...)
//!
//! Broker pipes (private, handed over by the service; one per direction):
//!   broker  10 frame: width u32 LE, height u32 LE, BGRA rows (width * 4 bytes each)
//!   broker  11 state: locked u8, input desktop name UTF-8
//!   helper  12 input: one phone input message (types 1..=6, docs/remote-desktop/14)

pub const SERVICE_PIPE: &str = r"\\.\pipe\pygg-sync-desk-unlock";
pub const SERVICE_NAME: &str = "PyggSyncDeskUnlock";
pub const UNLOCK_LABEL: &str = "pygg-sync desk-unlock v1";
/// How long a granted broker may run.
pub const LEASE_MS: u32 = 5 * 60 * 1000;
/// How long the phone has to answer a challenge.
pub const CHALLENGE_MS: i64 = 60_000;

pub const HELLO: u8 = 1;
pub const CHALLENGE: u8 = 2;
pub const AUTH: u8 = 3;
pub const GRANTED: u8 = 4;
pub const DENIED: u8 = 5;
pub const FRAME: u8 = 10;
pub const STATE: u8 = 11;
pub const INPUT: u8 = 12;

/// Reasons sent to the phone in message 135 (0 = granted).
pub const DENIED_NOT_INSTALLED: u8 = 1;
pub const DENIED_NOT_ALLOWED: u8 = 2;
pub const DENIED_EXPIRED: u8 = 3;
pub const DENIED_OTHER: u8 = 4;
pub const DENIED_NOT_LOCKED: u8 = 5;
/// Sent by the helper when the broker stopped while the PC is still locked (lease over, error).
pub const ENDED: u8 = 6;

/// The largest message: one frame.
pub const MAX_MESSAGE: usize = 9 + MAX_SIDE * MAX_SIDE / 2 * 4;
/// Frames are at most 8K UHD-sized (7680 x 4320 fits: the bound is side x side / 2 pixels).
pub const MAX_SIDE: usize = 8192;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Challenge { pub nonce: [u8; 32], pub session: u32, pub expires_ms: i64 }

impl Challenge {
    pub fn encode(&self) -> Vec<u8> {
        let mut v = self.nonce.to_vec();
        v.extend_from_slice(&self.session.to_be_bytes());
        v.extend_from_slice(&self.expires_ms.to_be_bytes());
        v
    }
    pub fn decode(b: &[u8]) -> Option<Challenge> {
        if b.len() != 44 { return None; }
        Some(Challenge { nonce: b[..32].try_into().ok()?, session: u32::from_be_bytes(b[32..36].try_into().ok()?), expires_ms: i64::from_be_bytes(b[36..44].try_into().ok()?) })
    }
}

/// What the phone signs.
pub fn unlock_message(c: &Challenge) -> Vec<u8> {
    pygg_sync_e2ee::frame(UNLOCK_LABEL, &[&c.nonce, &c.session.to_be_bytes(), &c.expires_ms.to_be_bytes()])
}

pub fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

pub fn write_msg(w: &mut impl std::io::Write, kind: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut b = Vec::with_capacity(5 + payload.len());
    b.extend_from_slice(&((payload.len() + 1) as u32).to_le_bytes());
    b.push(kind);
    b.extend_from_slice(payload);
    w.write_all(&b)?;
    w.flush()
}

pub fn read_msg(r: &mut impl std::io::Read, max: usize) -> std::io::Result<(u8, Vec<u8>)> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let len = u32::from_le_bytes(len) as usize;
    if len == 0 || len > max { return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "bad message length")); }
    let mut b = vec![0u8; len];
    r.read_exact(&mut b)?;
    let kind = b.remove(0);
    Ok((kind, b))
}

/// Phone ed25519 keys allowed to unlock, as written by `install` (64 hex characters each).
pub fn parse_allowlist(json: &str) -> Vec<[u8; 32]> {
    let Ok(v) = serde_json::from_str::<serde_json::Value>(json) else { return Vec::new() };
    v["phones"].as_array().map(|a| a.iter().filter_map(|p| hex32(p.as_str()?)).collect()).unwrap_or_default()
}

pub fn hex32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 { return None; }
    let mut out = [0u8; 32];
    for (i, o) in out.iter_mut().enumerate() { *o = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?; }
    Some(out)
}

/// The phone key (from `allowed`) that made `sig` over the challenge, if any.
pub fn verify_any(allowed: &[[u8; 32]], c: &Challenge, sig: &[u8]) -> Option<[u8; 32]> {
    let sig: [u8; 64] = sig.try_into().ok()?;
    let msg = unlock_message(c);
    allowed.iter().copied().find(|k| pygg_sync_e2ee::verify(k, &msg, &sig).is_ok())
}

#[cfg(windows)]
pub mod client;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn challenge_round_trip_and_signature() {
        let c = Challenge { nonce: [7; 32], session: 3, expires_ms: 1_800_000_000_000 };
        assert_eq!(Challenge::decode(&c.encode()), Some(c.clone()));
        assert_eq!(Challenge::decode(&[0; 43]), None);
        let keys = pygg_sync_e2ee::Keys::generate();
        let other = pygg_sync_e2ee::Keys::generate();
        let sig = keys.sign(&unlock_message(&c));
        let pubk = keys.public().ed25519;
        assert_eq!(verify_any(&[other.public().ed25519, pubk], &c, &sig), Some(pubk));
        assert_eq!(verify_any(&[other.public().ed25519], &c, &sig), None);
        let mut c2 = c.clone();
        c2.session = 4;
        assert_eq!(verify_any(&[pubk], &c2, &sig), None, "bound to the session");
        assert_eq!(verify_any(&[pubk], &c, &sig[..63]), None);
    }

    #[test]
    fn messages_are_length_checked() {
        let mut b = Vec::new();
        write_msg(&mut b, AUTH, &[1, 2, 3]).unwrap();
        assert_eq!(read_msg(&mut &b[..], 16).unwrap(), (AUTH, vec![1, 2, 3]));
        assert!(read_msg(&mut &b[..], 3).is_err(), "over the limit");
        assert!(read_msg(&mut &[0u8, 0, 0, 0][..], 16).is_err(), "empty");
    }

    #[test]
    fn allowlist() {
        let k = "ab".repeat(32);
        assert_eq!(parse_allowlist(&format!(r#"{{"phones":["{k}","zz",""]}}"#)), vec![[0xab; 32]]);
        assert!(parse_allowlist("nope").is_empty());
    }
}

#[cfg(test)]
mod vector {
    /// Same bytes as apps/mobile/test/desk_unlock_test.dart.
    #[test]
    fn matches_the_phone() {
        let c = super::Challenge { nonce: [7; 32], session: 3, expires_ms: 1_800_000_000_000 };
        let hex: String = super::unlock_message(&c).iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, "00000018707967672d73796e63206465736b2d756e6c6f636b207631000000200707070707070707070707070707070707070707070707070707070707070707000000040000000300000008000001a3185c5000");
    }
}
