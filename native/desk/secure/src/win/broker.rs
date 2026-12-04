//! The lock-screen broker: SYSTEM, in the console session. Captures and types only while the session
//! is locked; everything else is the user-level helper's job.
use super::*;
use crate::input;
use desk_secure::*;
use std::fs::File;
use std::os::windows::io::FromRawHandle;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;
use std::time::{Duration, Instant};
use windows::core::Interface;
use windows::Win32::Foundation::{HANDLE, HMODULE};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId;
use windows::Win32::System::StationsAndDesktops::*;

/// At most this many frames a second go to the helper (a lock screen hardly moves).
const MAX_FPS: u64 = 10;

pub fn run(frames: &str, input_h: &str, lease: &str) {
    let (Ok(fh), Ok(ih)) = (frames.parse::<usize>(), input_h.parse::<usize>()) else { return };
    let lease = Duration::from_millis(lease.parse::<u64>().unwrap_or(0).min(LEASE_MS as u64));
    // SAFETY: the service passed these inherited handles for us alone.
    let (mut out, mut inp) = unsafe { (File::from_raw_handle(fh as *mut _), File::from_raw_handle(ih as *mut _)) };
    let end = Instant::now() + lease;
    let session = own_session();
    let user = session_user(session);
    log("broker", &format!("started in session {session}, lease {} s", lease.as_secs()));
    if user.is_empty() { log("broker", "no signed-in user: ending"); return; }

    let closed = Arc::new(AtomicBool::new(false));
    let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(256);
    {
        let closed = closed.clone();
        std::thread::spawn(move || {
            loop {
                match read_msg(&mut inp, 300) {
                    Ok((INPUT, b)) => { if tx.try_send(b).is_err() { /* full: drop, the phone's own rate limit keeps this rare */ } }
                    _ => break,
                }
            }
            closed.store(true, Ordering::SeqCst);
        });
    }

    input::CONTROL.store(true, Ordering::SeqCst);
    let mut cur_desk = String::new();
    let mut cap: Option<Cap> = None;
    let mut sent_state: Option<(bool, String)> = None;
    let mut unlocked_since: Option<Instant> = None;
    let mut last_frame = Instant::now() - Duration::from_secs(1);
    let mut pending: Option<Vec<u8>> = None; // newest frame not yet sent (rate limit)
    // The lock curtain hides the PIN box: Space lifts it once, so the phone shows the box straight away.
    let mut nudged = false;
    let mut last_nudge = Instant::now() - Duration::from_secs(10);
    let (mut frames, mut applied, mut dropped) = (0u64, 0u64, 0u64);
    let reason = loop {
        if Instant::now() >= end { break "lease over"; }
        if closed.load(Ordering::SeqCst) { break "helper closed the pipe"; }
        // Bound to this console session and the user who was signed in when it was granted.
        // SAFETY: plain query.
        if unsafe { WTSGetActiveConsoleSessionId() } != session { break "the console moved to another session"; }
        if session_user(session) != user { break "the signed-in user changed"; }
        let locked = session_locked(session) == Some(true);
        if locked { unlocked_since = None } else if unlocked_since.get_or_insert_with(Instant::now).elapsed() > Duration::from_secs(2) { break "unlocked"; }

        // Follow the input desktop: the lock curtain is on "Default", the PIN box on "Winlogon".
        // SAFETY: the handle becomes the thread's desktop or is closed.
        let name = unsafe {
            match OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_ACCESS_FLAGS(0x10000000)) {
                Ok(h) => {
                    let n = desk_name(h);
                    if n != cur_desk {
                        cap = None;
                        pending = None;
                        input::release_all();
                        if SetThreadDesktop(h).is_ok() { cur_desk = n.clone(); } else { let _ = CloseDesktop(h); }
                    } else { let _ = CloseDesktop(h); }
                    n
                }
                Err(_) => String::new(),
            }
        };
        let state = (locked, name.clone());
        if sent_state.as_ref() != Some(&state) {
            let mut b = vec![locked as u8];
            b.extend_from_slice(name.as_bytes());
            if write_msg(&mut out, STATE, &b).is_err() { break "pipe closed"; }
            sent_state = Some(state);
        }

        if !locked || name.is_empty() || name != cur_desk {
            cap = None;
            // Unlocked or unknown: no input reaches the PC through here.
            while let Ok(_) = rx.try_recv() { dropped += 1; }
            std::thread::sleep(Duration::from_millis(100));
            continue;
        }

        // The phone's input goes only to the PIN box's desktop, "Winlogon". This thread is attached to
        // it, and Windows refuses SendInput from a thread whose desktop is no longer the input one, so
        // nothing typed here can reach the user's desktop once the PC unlocks (Codex U2 re-review).
        // On the lock curtain ("Default", shared with the user's desktop) the phone's input is never
        // typed: a tap there only asks for the curtain to be lifted (below).
        let on_logon = name.eq_ignore_ascii_case("Winlogon");
        let mut wants_box = false;
        while let Ok(b) = rx.try_recv() {
            match input::parse(&b) {
                Some(input::Msg::Display(_)) | None => dropped += 1,
                Some(_) if !on_logon => { wants_box = true; dropped += 1; }
                // Checked again right before typing.
                Some(m) => { if session_locked(session) == Some(true) && input::apply(&m) { applied += 1 } else { dropped += 1 } }
            }
        }
        // The curtain hides the PIN box: one Space lifts it (when the curtain first shows, and when the
        // phone taps it again, at most every 2 s). The lock is checked right before; this single key is
        // the only thing ever typed on "Default".
        if !on_logon && name.eq_ignore_ascii_case("Default") && (!nudged || wants_box) && last_nudge.elapsed() > Duration::from_secs(2)
            && session_locked(session) == Some(true) {
            nudged = true;
            last_nudge = Instant::now();
            let _ = input::apply(&input::Msg::Key { vk: 0x20, down: true });
            let _ = input::apply(&input::Msg::Key { vk: 0x20, down: false });
        }

        if cap.is_none() {
            match Cap::open() {
                Ok(c) => {
                    *input::DISPLAY_RECT.lock().unwrap() = c.rect;
                    cap = Some(c);
                }
                Err(e) => { log("broker", &format!("capture on '{name}': {e}")); std::thread::sleep(Duration::from_millis(250)); continue; }
            }
        }
        match cap.as_mut().unwrap().grab(50) {
            Err(_) => { cap = None; continue; } // desktop switch: reopen on the next turn
            Ok(Some(f)) => pending = Some(f),
            Ok(None) => {}
        }
        if pending.is_some() && last_frame.elapsed() >= Duration::from_millis(1000 / MAX_FPS) {
            let f = pending.take().unwrap();
            // A frame right after a desktop switch is black: still sent, the next one follows.
            if write_msg(&mut out, FRAME, &f).is_err() { break "pipe closed"; }
            frames += 1;
            last_frame = Instant::now();
        }
    };
    input::release_all();
    log("broker", &format!("ended: {reason}; {frames} frames, {applied} inputs applied, {dropped} dropped"));
}

fn desk_name(h: HDESK) -> String {
    let mut name = [0u16; 64];
    let mut need = 0u32;
    // SAFETY: sized buffer.
    let ok = unsafe { GetUserObjectInformationW(HANDLE(h.0), UOI_NAME, Some(name.as_mut_ptr() as *mut _), 128, Some(&mut need)).is_ok() };
    if !ok { return String::new(); }
    let len = name.iter().position(|&c| c == 0).unwrap_or(64);
    String::from_utf16_lossy(&name[..len])
}

struct Cap { device: ID3D11Device, ctx: ID3D11DeviceContext, dupl: IDXGIOutputDuplication, staging: Option<ID3D11Texture2D>, rect: (i32, i32, i32, i32) }

impl Cap {
    /// The primary display, on its own adapter.
    fn open() -> Result<Cap, String> {
        // SAFETY: plain DXGI/D3D11 setup; COM objects are reference counted.
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1().map_err(|e| e.to_string())?;
            let mut ai = 0;
            while let Ok(adapter) = factory.EnumAdapters1(ai) {
                let mut oi = 0;
                while let Ok(o) = adapter.EnumOutputs(oi) {
                    let d = o.GetDesc().map_err(|e| e.to_string())?;
                    let r = d.DesktopCoordinates;
                    if d.AttachedToDesktop.as_bool() && r.left == 0 && r.top == 0 {
                        let o1: IDXGIOutput1 = o.cast().map_err(|e| e.to_string())?;
                        let (mut device, mut ctx) = (None, None);
                        D3D11CreateDevice(&adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(), D3D11_CREATE_DEVICE_BGRA_SUPPORT, None, D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut ctx)).map_err(|e| e.to_string())?;
                        let device = device.unwrap();
                        let dupl = o1.DuplicateOutput(&device).map_err(|e| format!("DuplicateOutput: {e}"))?;
                        return Ok(Cap { device, ctx: ctx.unwrap(), dupl, staging: None, rect: (r.left, r.top, r.right, r.bottom) });
                    }
                    oi += 1;
                }
                ai += 1;
            }
            Err("no primary display".into())
        }
    }

    /// A new frame as the FRAME payload (width, height, BGRA rows), None on timeout.
    fn grab(&mut self, wait_ms: u32) -> Result<Option<Vec<u8>>, String> {
        // SAFETY: the frame is released after copying; mapped memory is read within its pitch.
        unsafe {
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut res = None;
            match self.dupl.AcquireNextFrame(wait_ms, &mut info, &mut res) {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(None),
                Err(e) => return Err(e.to_string()),
            }
            if info.LastPresentTime == 0 { let _ = self.dupl.ReleaseFrame(); return Ok(None); } // pointer only
            let tex: ID3D11Texture2D = match res.unwrap().cast() { Ok(t) => t, Err(e) => { let _ = self.dupl.ReleaseFrame(); return Err(e.to_string()); } };
            let mut d = D3D11_TEXTURE2D_DESC::default();
            tex.GetDesc(&mut d);
            if d.Format != DXGI_FORMAT_B8G8R8A8_UNORM { let _ = self.dupl.ReleaseFrame(); return Err(format!("unsupported format {:?}", d.Format)); }
            if self.staging.is_none() {
                let sd = D3D11_TEXTURE2D_DESC { Width: d.Width, Height: d.Height, MipLevels: 1, ArraySize: 1, Format: d.Format, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                    Usage: D3D11_USAGE_STAGING, BindFlags: 0, CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32, MiscFlags: 0 };
                let mut s = None;
                if let Err(e) = self.device.CreateTexture2D(&sd, None, Some(&mut s)) { let _ = self.dupl.ReleaseFrame(); return Err(e.to_string()); }
                self.staging = s;
            }
            let st = self.staging.as_ref().unwrap();
            self.ctx.CopyResource(st, &tex);
            let _ = self.dupl.ReleaseFrame();
            let mut m = D3D11_MAPPED_SUBRESOURCE::default();
            self.ctx.Map(st, 0, D3D11_MAP_READ, 0, Some(&mut m)).map_err(|e| e.to_string())?;
            let (w, h) = (d.Width as usize, d.Height as usize);
            let mut out = Vec::with_capacity(8 + w * h * 4);
            out.extend_from_slice(&(w as u32).to_le_bytes());
            out.extend_from_slice(&(h as u32).to_le_bytes());
            for y in 0..h {
                out.extend_from_slice(std::slice::from_raw_parts((m.pData as *const u8).add(y * m.RowPitch as usize), w * 4));
            }
            self.ctx.Unmap(st, 0);
            Ok(Some(out))
        }
    }
}
