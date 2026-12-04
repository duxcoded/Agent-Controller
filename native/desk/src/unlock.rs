//! Unlocking the locked PC from the phone (docs/remote-desktop/17, U2), the helper's part. The helper
//! stays an ordinary user process; it only relays:
//!
//! - phone `9` (wants to unlock) -> asks the SYSTEM service for a challenge -> phone `134`;
//! - phone `8` (signature) -> service; the answer goes back as phone `135` (0 = granted, else
//!   a reason from `desk_secure::DENIED_*`);
//! - once granted: the broker's lock-screen frames replace the helper's own capture, and the phone's
//!   input goes to the broker (which checks it again and types only while the PC is locked).
//!
//! Only sessions with control can ask (the agent opened them with `perm = control`).
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

static WANT: AtomicBool = AtomicBool::new(false);
static SIG: Mutex<Option<Vec<u8>>> = Mutex::new(None);
/// Messages for the phone's `ctl` channel (134, 135), sent by the WebRTC loop.
pub static OUT: Mutex<VecDeque<Vec<u8>>> = Mutex::new(VecDeque::new());
/// A broker is connected.
static ACTIVE: AtomicBool = AtomicBool::new(false);
/// What the broker last said: the session is locked.
static BROKER_LOCKED: AtomicBool = AtomicBool::new(false);
/// Input for the broker, written by its own thread so a stalled broker never blocks the WebRTC loop.
static TO_BROKER: Mutex<Option<std::sync::mpsc::SyncSender<Vec<u8>>>> = Mutex::new(None);
/// The newest lock-screen frame: width, height, BGRA; and its sequence number.
pub static LATEST: Mutex<Option<(u32, u32, Vec<u8>)>> = Mutex::new(None);
pub static FRAME_SEQ: AtomicU64 = AtomicU64::new(0);

pub fn active() -> bool { ACTIVE.load(Ordering::SeqCst) }

/// The encoder takes NV12 (a bench mode): broker frames (BGRA) cannot be shown, so unlocking is off.
pub static NV12: AtomicBool = AtomicBool::new(false);

/// Phone -> PC on `ctl`: 9 = wants to unlock, 8 + 64 bytes = signature. True when handled here.
pub fn on_ctl(data: &[u8]) -> bool {
    match data {
        [9] => {
            if NV12.load(Ordering::SeqCst) { say(&[135, desk_secure::DENIED_OTHER]); }
            else if crate::input::CONTROL.load(Ordering::SeqCst) { WANT.store(true, Ordering::SeqCst); } else { say(&[135, desk_secure::DENIED_NOT_ALLOWED]); }
            true
        }
        [8, sig @ ..] if sig.len() == 64 => { *SIG.lock().unwrap() = Some(sig.to_vec()); true }
        _ => false,
    }
}

/// Phone input (types 1..=6) while a broker serves the locked PC: goes to the broker (or is dropped
/// when it cannot keep up). True when it was meant for the broker.
pub fn forward(data: &[u8]) -> bool {
    if !active() || !BROKER_LOCKED.load(Ordering::SeqCst) || !crate::input::CONTROL.load(Ordering::SeqCst) { return false; }
    if !matches!(data.first(), Some(1..=6)) { return false; }
    if let Some(tx) = TO_BROKER.lock().unwrap().as_ref() { let _ = tx.try_send(data.to_vec()); }
    true
}

fn say(m: &[u8]) { OUT.lock().unwrap().push_back(m.to_vec()); }

/// Started once per helper: waits for the phone to ask.
pub fn start() {
    std::thread::spawn(|| loop {
        std::thread::sleep(Duration::from_millis(100));
        if !WANT.swap(false, Ordering::SeqCst) || active() { continue; }
        run_once();
    });
}

#[cfg(windows)]
fn run_once() {
    use desk_secure::*;
    *SIG.lock().unwrap() = None;
    let pending = match client::challenge() {
        Ok(p) => p,
        Err(r) => { println!("unlock: no challenge (reason {r})"); say(&[135, r]); return; }
    };
    let mut m = vec![134u8];
    m.extend_from_slice(&pending.challenge.encode());
    say(&m);
    println!("unlock: challenge sent to the phone");
    let deadline = Instant::now() + Duration::from_millis(CHALLENGE_MS as u64);
    let sig = loop {
        if let Some(s) = SIG.lock().unwrap().take() { break Some(s); }
        if Instant::now() >= deadline || crate::webrtc::STOP.load(Ordering::Relaxed) { break None; }
        std::thread::sleep(Duration::from_millis(50));
    };
    let Some(sig) = sig else { say(&[135, DENIED_EXPIRED]); println!("unlock: the phone did not sign in time"); return };
    let broker = match pending.authorize(&sig) {
        Ok(b) => b,
        Err(r) => { println!("unlock: refused (reason {r})"); say(&[135, r]); return; }
    };
    println!("unlock: granted, lease {} s", broker.lease_ms / 1000);
    let mut writer = broker.input;
    let (tx, rx) = std::sync::mpsc::sync_channel::<Vec<u8>>(256);
    std::thread::spawn(move || { while let Ok(m) = rx.recv() { if write_msg(&mut writer, INPUT, &m).is_err() { break; } } });
    *TO_BROKER.lock().unwrap() = Some(tx);
    BROKER_LOCKED.store(true, Ordering::SeqCst);
    ACTIVE.store(true, Ordering::SeqCst);
    say(&[135, 0]);
    let mut pipe = broker.frames;
    let mut frames = 0u64;
    loop {
        match read_msg(&mut pipe, MAX_MESSAGE) {
            Ok((FRAME, b)) if b.len() >= 8 => {
                let w = u32::from_le_bytes(b[..4].try_into().unwrap());
                let h = u32::from_le_bytes(b[4..8].try_into().unwrap());
                let size = (w as usize).checked_mul(h as usize).and_then(|p| p.checked_mul(4)).and_then(|p| p.checked_add(8));
                if w == 0 || h == 0 || w as usize > MAX_SIDE || h as usize > MAX_SIDE || size != Some(b.len()) { break; }
                *LATEST.lock().unwrap() = Some((w, h, b[8..].to_vec()));
                FRAME_SEQ.fetch_add(1, Ordering::SeqCst);
                frames += 1;
            }
            Ok((STATE, b)) if !b.is_empty() => {
                BROKER_LOCKED.store(b[0] == 1, Ordering::SeqCst);
                println!("unlock: broker says locked={} desktop={}", b[0] == 1, String::from_utf8_lossy(&b[1..]));
            }
            _ => break,
        }
    }
    ACTIVE.store(false, Ordering::SeqCst);
    BROKER_LOCKED.store(false, Ordering::SeqCst);
    *TO_BROKER.lock().unwrap() = None;
    *LATEST.lock().unwrap() = None;
    println!("unlock: broker ended after {frames} frames");
    // Still locked: the phone shows its locked card again and may ask anew.
    if crate::lockstate::current() == crate::lockstate::LOCKED { say(&[135, ENDED]); }
}

#[cfg(not(windows))]
fn run_once() { say(&[135, desk_secure::DENIED_NOT_INSTALLED]); }
