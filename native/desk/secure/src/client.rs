//! The helper's side: ask the service for a challenge, hand it the phone's signature, and receive
//! the private pipe to the lock-screen broker.
use super::*;
use std::fs::File;
use std::os::windows::io::{AsRawHandle, FromRawHandle, RawHandle};
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::Pipes::GetNamedPipeServerSessionId;

pub struct Pending { pipe: File, pub challenge: Challenge }

/// Connects to the service. Err = a reason for message 135.
pub fn challenge() -> Result<Pending, u8> {
    use std::os::windows::fs::OpenOptionsExt;
    // FILE_GENERIC_READ | FILE_WRITE_DATA: what the service's pipe grants interactive users.
    let mut pipe = std::fs::OpenOptions::new().access_mode(0x12008b).open(SERVICE_PIPE).map_err(|_| DENIED_NOT_INSTALLED)?;
    // Only the real service runs in session 0: a user process that took the pipe's name first cannot.
    // (Asked of the pipe itself: a user process may not open the service's process to ask it.)
    let mut session = u32::MAX;
    // SAFETY: the handle is the open pipe; the out-parameter is a plain integer.
    let ok = unsafe { GetNamedPipeServerSessionId(HANDLE(pipe.as_raw_handle()), &mut session).is_ok() };
    if !ok || session != 0 { return Err(DENIED_OTHER); }
    write_msg(&mut pipe, HELLO, &[]).map_err(|_| DENIED_OTHER)?;
    match read_msg(&mut pipe, 64) {
        Ok((CHALLENGE, b)) => Challenge::decode(&b).map(|challenge| Pending { pipe, challenge }).ok_or(DENIED_OTHER),
        Ok((DENIED, b)) => Err(*b.first().unwrap_or(&DENIED_OTHER)),
        _ => Err(DENIED_OTHER),
    }
}

/// The broker's two pipes (frames come in on one, input goes out on the other) and how long it may run.
pub struct Broker { pub frames: File, pub input: File, pub lease_ms: u32 }

impl Pending {
    pub fn authorize(mut self, sig: &[u8]) -> Result<Broker, u8> {
        if sig.len() != 64 { return Err(DENIED_OTHER); }
        write_msg(&mut self.pipe, AUTH, sig).map_err(|_| DENIED_OTHER)?;
        match read_msg(&mut self.pipe, 64) {
            Ok((GRANTED, b)) if b.len() == 20 => {
                let f = u64::from_le_bytes(b[..8].try_into().unwrap());
                let i = u64::from_le_bytes(b[8..16].try_into().unwrap());
                let lease_ms = u32::from_le_bytes(b[16..].try_into().unwrap());
                if f == 0 || i == 0 || f == i { return Err(DENIED_OTHER); }
                // SAFETY: the service duplicated these handles into this process for us alone; we own them now.
                let (frames, input) = unsafe { (File::from_raw_handle(f as usize as RawHandle), File::from_raw_handle(i as usize as RawHandle)) };
                Ok(Broker { frames, input, lease_ms })
            }
            Ok((DENIED, b)) => Err(*b.first().unwrap_or(&DENIED_OTHER)),
            _ => Err(DENIED_OTHER),
        }
    }
}
