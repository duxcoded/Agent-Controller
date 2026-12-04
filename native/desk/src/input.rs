//! Remote control (docs/remote-desktop/14, Codex rounds 11 and 12): messages from the phone's `ctl`
//! and `move` data channels, validated strictly, injected with SendInput. Only for `perm = control`.
//!
//! Messages, little-endian, first byte = type:
//!   1 move    x u16, y u16, seq u16                (0..65535 across the display being shown)
//!   2 button  button u8 (0 left, 1 right, 2 middle), down u8, x u16, y u16, seq u16
//!   3 wheel   dx i16, dy i16                       (quarter notches: phone-style smooth scrolling)
//!   4 key     vk u16, down u8                      (allowed keys only)
//!   5 text    UTF-8, 1..=256 bytes                 (KEYEVENTF_UNICODE)
//!   6 release                                      (lift everything this session holds)
//!   7 display index u8                             (handled by the caller, also in view mode)
//!
//! `seq` is one counter the phone shares between moves and clicks. The two channels have no common
//! order, so a move older than the last click is dropped: it cannot pull the pointer off the spot a
//! click (or a drag) was made at (round 12, item 3).
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Instant;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN};

/// Counters for the helper's progress log: applied, refused (control off, rate, paused, SendInput failed).
pub static APPLIED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
pub static REFUSED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Set once the agent opened this session with `perm = control`.
pub static CONTROL: AtomicBool = AtomicBool::new(false);

/// The display being shown, in virtual-desktop pixels (left, top, right, bottom): DXGI's DesktopCoordinates.
pub static DISPLAY_RECT: Mutex<(i32, i32, i32, i32)> = Mutex::new((0, 0, 1, 1));

/// While the display changes, pointer input waits (round 12, item 4): the phone may still show the
/// old display. Set when a switch starts, cleared shortly after the new display's first frame.
pub static PAUSED: AtomicBool = AtomicBool::new(false);

#[derive(Debug, PartialEq, Eq)]
pub enum Msg<'a> {
    Move { x: u16, y: u16, seq: u16 },
    Button { button: u8, down: bool, x: u16, y: u16, seq: u16 },
    Wheel { dx: i16, dy: i16 },
    Key { vk: u16, down: bool },
    Text(&'a str),
    Release,
    Display(u8),
}

fn u16le(b: &[u8], i: usize) -> u16 { u16::from_le_bytes([b[i], b[i + 1]]) }

/// Exact lengths and ranges; anything else is None (the caller counts it as malformed).
pub fn parse(b: &[u8]) -> Option<Msg<'_>> {
    let (&t, rest) = b.split_first()?;
    let flag = |v: u8| match v { 0 => Some(false), 1 => Some(true), _ => None };
    Some(match t {
        1 if rest.len() == 6 => Msg::Move { x: u16le(rest, 0), y: u16le(rest, 2), seq: u16le(rest, 4) },
        2 if rest.len() == 8 && rest[0] <= 2 => Msg::Button { button: rest[0], down: flag(rest[1])?, x: u16le(rest, 2), y: u16le(rest, 4), seq: u16le(rest, 6) },
        3 if rest.len() == 4 => {
            let (dx, dy) = (u16le(rest, 0) as i16, u16le(rest, 2) as i16);
            if dx.unsigned_abs() > 80 || dy.unsigned_abs() > 80 { return None; }
            Msg::Wheel { dx, dy }
        }
        4 if rest.len() == 3 && allowed_vk(u16le(rest, 0)) => Msg::Key { vk: u16le(rest, 0), down: flag(rest[2])? },
        5 if !rest.is_empty() && rest.len() <= 256 => Msg::Text(std::str::from_utf8(rest).ok()?),
        6 if rest.is_empty() => Msg::Release,
        7 if rest.len() == 1 => Msg::Display(rest[0]),
        _ => return None,
    })
}

/// Keys the phone may press (keyboard bar and shortcuts). Text goes as `text`, not keys.
pub fn allowed_vk(vk: u16) -> bool {
    matches!(vk,
        0x08 | 0x09 | 0x0D | 0x1B | 0x20 // Backspace, Tab, Enter, Esc, Space
        | 0x21..=0x28 // PgUp, PgDn, End, Home, arrows
        | 0x2C | 0x2D | 0x2E // PrintScreen, Insert, Delete
        | 0x30..=0x39 | 0x41..=0x5A // digits, letters
        | 0x5B | 0x5C | 0x5D // Win, Win, Apps
        | 0x70..=0x7B // F1-F12
        | 0x10 | 0x11 | 0x12 | 0xA0..=0xA5 // Shift, Ctrl, Alt (either side)
        | 0xBA..=0xC0 | 0xDB..=0xDF) // punctuation
}

fn extended(vk: u16) -> bool { matches!(vk, 0x21..=0x28 | 0x2C | 0x2D | 0x2E | 0x5B | 0x5C | 0x5D | 0xA3 | 0xA5) }

/// What this session holds down, so it can always be lifted (never touches keys it did not press).
#[derive(Default)]
pub struct Held { keys: Vec<u16>, buttons: [bool; 3], window: Option<Instant>, count: u32, text: u32, last_button_seq: Option<u16> }

static HELD: Mutex<Option<Held>> = Mutex::new(None);

fn send(inputs: &[INPUT]) -> bool {
    // SAFETY: a slice of fully initialised INPUT structures, with its element size.
    let n = unsafe { SendInput(inputs, std::mem::size_of::<INPUT>() as i32) };
    n as usize == inputs.len()
}

fn mouse(flags: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: i32) -> INPUT {
    INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: data as u32, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}
fn keyboard(vk: u16, scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } } }
}

/// 0..65535 across the shown display -> SendInput's 0..65535 across the whole virtual desktop.
fn absolute(x: u16, y: u16) -> (i32, i32) {
    let (l, t, r, b) = *DISPLAY_RECT.lock().unwrap();
    // SAFETY: plain metric queries.
    let (vx, vy, vw, vh) = unsafe { (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1), GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1)) };
    let px = l as i64 + (x as i64 * ((r - l - 1).max(0) as i64) + 32767) / 65535;
    let py = t as i64 + (y as i64 * ((b - t - 1).max(0) as i64) + 32767) / 65535;
    let ax = ((px - vx as i64) * 65535 + (vw as i64 - 1) / 2) / (vw as i64 - 1).max(1);
    let ay = ((py - vy as i64) * 65535 + (vh as i64 - 1) / 2) / (vh as i64 - 1).max(1);
    (ax.clamp(0, 65535) as i32, ay.clamp(0, 65535) as i32)
}

/// `a` is older than `b` in the phone's wrapping 16-bit counter.
fn older(a: u16, b: u16) -> bool { a != b && b.wrapping_sub(a) < 0x8000 }

/// Applies one input message (not `Display`). False when refused (control off, rate limit, paused,
/// stale move, injection failed).
pub fn apply(m: &Msg) -> bool {
    let ok = apply_inner(m);
    (if ok { &APPLIED } else { &REFUSED }).fetch_add(1, Ordering::Relaxed);
    ok
}
fn apply_inner(m: &Msg) -> bool {
    if !CONTROL.load(Ordering::Relaxed) { return false; }
    let mut g = HELD.lock().unwrap();
    let held = g.get_or_insert_with(Held::default);
    // Lifting a key or button is never refused (rate limit, pause).
    let lifting = matches!(m, Msg::Release | Msg::Key { down: false, .. } | Msg::Button { down: false, .. });
    if !lifting && PAUSED.load(Ordering::Relaxed) && matches!(m, Msg::Move { .. } | Msg::Button { .. } | Msg::Wheel { .. }) { return false; }
    // Rate limit: 500 messages and 20 texts a second.
    let now = Instant::now();
    if held.window.is_none_or(|w| now.duration_since(w).as_secs() >= 1) { held.window = Some(now); held.count = 0; held.text = 0; }
    held.count += 1;
    if !lifting && (held.count > 500 || (matches!(m, Msg::Text(_)) && { held.text += 1; held.text > 20 })) { return false; }
    let abs = MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | MOUSEEVENTF_MOVE;
    match *m {
        Msg::Move { x, y, seq } => {
            if held.last_button_seq.is_some_and(|b| older(seq, b) || seq == b) { return false; }
            let (ax, ay) = absolute(x, y);
            send(&[mouse(abs, ax, ay, 0)])
        }
        Msg::Button { button, down, x, y, seq } => {
            let i = button as usize;
            if !down && !held.buttons[i] { return true; } // never lift what this session did not press
            let f = match (button, down) {
                (0, true) => MOUSEEVENTF_LEFTDOWN, (0, false) => MOUSEEVENTF_LEFTUP,
                (1, true) => MOUSEEVENTF_RIGHTDOWN, (1, false) => MOUSEEVENTF_RIGHTUP,
                (_, true) => MOUSEEVENTF_MIDDLEDOWN, (_, false) => MOUSEEVENTF_MIDDLEUP,
            };
            let (ax, ay) = absolute(x, y);
            // Move and press in one call, so the click lands exactly where the phone said.
            let ok = send(&[mouse(abs, ax, ay, 0), mouse(f | abs, ax, ay, 0)]);
            if ok { held.buttons[i] = down; }
            // A click may have put the caret in a text box: the phone shows its keyboard then.
            if ok && !down && button == 0 { crate::focus::check_soon(); }
            if held.last_button_seq.is_none_or(|b| older(b, seq)) { held.last_button_seq = Some(seq); }
            ok
        }
        Msg::Wheel { dx, dy } => {
            let mut v = vec![];
            // A quarter of WHEEL_DELTA per unit: Windows apps scroll smoothly by partial notches.
            if dy != 0 { v.push(mouse(MOUSEEVENTF_WHEEL, 0, 0, dy as i32 * 30)); }
            if dx != 0 { v.push(mouse(MOUSEEVENTF_HWHEEL, 0, 0, dx as i32 * 30)); }
            v.is_empty() || send(&v)
        }
        Msg::Key { vk, down } => {
            if !down && !held.keys.contains(&vk) { return true; }
            let mut f = if down { KEYBD_EVENT_FLAGS(0) } else { KEYEVENTF_KEYUP };
            if extended(vk) { f |= KEYEVENTF_EXTENDEDKEY; }
            let ok = send(&[keyboard(vk, 0, f)]);
            if ok && !down && vk == 0x09 { crate::focus::check_soon(); } // Tab moves focus too
            if ok { if down { if !held.keys.contains(&vk) { held.keys.push(vk); } } else { held.keys.retain(|k| *k != vk); } }
            ok
        }
        Msg::Text(s) => {
            // UTF-16 units, surrogate pairs included, each down then up.
            let mut v = vec![];
            for u in s.encode_utf16() {
                v.push(keyboard(0, u, KEYEVENTF_UNICODE));
                v.push(keyboard(0, u, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP));
            }
            send(&v)
        }
        Msg::Release => lift(held),
        Msg::Display(_) => false,
    }
}

/// Lifts what this session holds; anything Windows refused stays recorded, for the next attempt
/// (round 12, item 5). True when everything was lifted.
fn lift(held: &mut Held) -> bool {
    let mut failed = vec![];
    for vk in std::mem::take(&mut held.keys).into_iter().rev() {
        let mut f = KEYEVENTF_KEYUP;
        if extended(vk) { f |= KEYEVENTF_EXTENDEDKEY; }
        if !send(&[keyboard(vk, 0, f)]) { failed.push(vk); }
    }
    held.keys = failed;
    let ups = [MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_MIDDLEUP];
    for (i, up) in ups.into_iter().enumerate() {
        if held.buttons[i] && send(&[mouse(up, 0, 0, 0)]) { held.buttons[i] = false; }
    }
    held.keys.is_empty() && !held.buttons.iter().any(|b| *b)
}

/// Lifts everything this session holds: channel closed, disconnect, stop, expiry, exit. A few tries.
pub fn release_all() {
    for _ in 0..3 {
        let done = HELD.lock().map(|mut g| g.as_mut().is_none_or(lift)).unwrap_or(true);
        if done { return; }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn strict_parsing() {
        assert_eq!(parse(&[1, 0, 0, 255, 255, 7, 0]), Some(Msg::Move { x: 0, y: 65535, seq: 7 }));
        assert_eq!(parse(&[1, 0, 0, 255, 255]), None, "the old move without seq");
        assert_eq!(parse(&[2, 0, 1, 1, 0, 2, 0, 9, 0]), Some(Msg::Button { button: 0, down: true, x: 1, y: 2, seq: 9 }));
        assert_eq!(parse(&[2, 3, 1, 0, 0, 0, 0, 0, 0]), None, "no such button");
        assert_eq!(parse(&[2, 0, 2, 0, 0, 0, 0, 0, 0]), None, "down is 0 or 1");
        assert_eq!(parse(&[3, 1, 0, 0xff, 0xff]), Some(Msg::Wheel { dx: 1, dy: -1 }));
        assert_eq!(parse(&[3, 100, 0, 0, 0]), None, "wheel bounded");
        assert_eq!(parse(&[3, 80, 0, 0, 0]), Some(Msg::Wheel { dx: 80, dy: 0 }));
        assert_eq!(parse(&[4, 0x41, 0, 1]), Some(Msg::Key { vk: 0x41, down: true }));
        assert_eq!(parse(&[4, 0x5B, 0, 0]), Some(Msg::Key { vk: 0x5B, down: false }), "Win is a key the bar offers");
        assert_eq!(parse(&[4, 0x01, 0, 1]), None, "mouse buttons are not keys");
        assert_eq!(parse(&[4, 0xFF, 0, 1]), None);
        assert_eq!(parse(&[5, b'h', b'i']), Some(Msg::Text("hi")));
        assert_eq!(parse(&[5, 0xff]), None, "UTF-8 only");
        assert_eq!(parse(&[5]), None);
        assert_eq!(parse(&[&[5u8][..], &[b'a'; 257][..]].concat()), None);
        assert_eq!(parse(&[6]), Some(Msg::Release));
        assert_eq!(parse(&[6, 0]), None);
        assert_eq!(parse(&[7, 1]), Some(Msg::Display(1)));
        assert_eq!(parse(&[99]), None);
        assert_eq!(parse(&[]), None);
    }
    #[test]
    fn wrapping_order() {
        assert!(older(1, 2) && !older(2, 1) && !older(5, 5));
        assert!(older(65535, 0), "wraps");
        assert!(!older(0, 65535));
    }
    #[test]
    fn view_only_injects_nothing() {
        CONTROL.store(false, Ordering::Relaxed);
        assert!(!apply(&Msg::Key { vk: 0x41, down: true }));
        assert!(!apply(&Msg::Text("x")));
    }
}
