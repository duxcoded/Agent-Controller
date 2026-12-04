//! U1 spike (docs/remote-desktop/17): can a SYSTEM process in the console session see the lock
//! screen and give it input? Not part of the product, never installed.
//!
//! `secure-spike launch <outdir> <seconds>`: run as SYSTEM (a one-off scheduled task, session 0).
//! Starts `broker` in the active console session on Winsta0\Winlogon with its own SYSTEM token.
//!
//! `secure-spike broker <outdir> <seconds>`: every 250 ms logs the lock state and the input desktop,
//! follows the input desktop (SetThreadDesktop) and captures with Desktop Duplication **only while
//! the input desktop is not "Default"** (the user's own desktop is never captured or saved). On the
//! first lock-screen frame it waits 2 s, presses Space once (shows the PIN / password box) and checks
//! that the picture changed. It types nothing else. Small grey BMPs of the secure desktop go to
//! <outdir>. Exits after <seconds>, or 5 s after the PC is unlocked again.
#![cfg(windows)]
use std::fmt::Write as _;
use std::io::Write as _;
use std::time::{Duration, Instant};

use windows::core::{Interface, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HMODULE};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC;
use windows::Win32::Graphics::Dxgi::*;
use windows::Win32::Security::{DuplicateTokenEx, SetTokenInformation, SecurityImpersonation, TokenPrimary, TokenSessionId, TOKEN_ALL_ACCESS};
use windows::Win32::System::RemoteDesktop::*;
use windows::Win32::System::StationsAndDesktops::*;
use windows::Win32::System::Threading::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;

struct Log(std::fs::File, Instant);
impl Log {
    fn new(path: &str) -> Log { Log(std::fs::OpenOptions::new().create(true).append(true).open(path).expect("log"), Instant::now()) }
    fn w(&mut self, s: &str) { let _ = writeln!(self.0, "{:8.3} {s}", self.1.elapsed().as_secs_f64()); let _ = self.0.flush(); }
}

fn wide(s: &str) -> Vec<u16> { s.encode_utf16().chain(Some(0)).collect() }

fn main() {
    let a: Vec<String> = std::env::args().collect();
    if a.len() < 4 { eprintln!("usage: secure-spike launch|broker <outdir> <seconds>"); std::process::exit(2); }
    let (out, secs) = (a[2].clone(), a[3].parse::<u64>().unwrap_or(120).min(600));
    std::fs::create_dir_all(&out).ok();
    match a[1].as_str() {
        "launch" => launch(&out, secs),
        "broker" => broker(&out, secs),
        _ => std::process::exit(2),
    }
}

fn whoami() -> String {
    let (mut sid, mut buf, mut n) = (0u32, PWSTR::null(), 0u32);
    // SAFETY: own process id; the WTS buffer is freed after reading.
    unsafe {
        let _ = windows::Win32::System::RemoteDesktop::ProcessIdToSessionId(GetCurrentProcessId(), &mut sid);
        let user = if WTSQuerySessionInformationW(Some(WTS_CURRENT_SERVER_HANDLE), WTS_CURRENT_SESSION, WTSUserName, &mut buf, &mut n).is_ok() && !buf.is_null() {
            let s = buf.to_string().unwrap_or_default(); WTSFreeMemory(buf.0 as *mut _); s
        } else { "?".into() };
        format!("pid {} session {sid} session-user '{user}' exe-user {}", GetCurrentProcessId(), std::env::var("USERNAME").unwrap_or_default())
    }
}

fn launch(out: &str, secs: u64) {
    let mut log = Log::new(&format!("{out}\\launch.log"));
    log.w(&format!("launch: {}", whoami()));
    // SAFETY: token handles are closed; strings outlive the call.
    unsafe {
        let console = WTSGetActiveConsoleSessionId();
        log.w(&format!("active console session {console}"));
        let mut own = HANDLE::default();
        if let Err(e) = OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &mut own) { log.w(&format!("OpenProcessToken: {e}")); return; }
        let mut tok = HANDLE::default();
        if let Err(e) = DuplicateTokenEx(own, TOKEN_ALL_ACCESS, None, SecurityImpersonation, TokenPrimary, &mut tok) { log.w(&format!("DuplicateTokenEx: {e}")); return; }
        if let Err(e) = SetTokenInformation(tok, TokenSessionId, &console as *const u32 as *const _, 4) { log.w(&format!("SetTokenInformation(session): {e}")); return; }
        let exe = std::env::current_exe().unwrap().display().to_string();
        let mut cmd = wide(&format!("\"{exe}\" broker \"{out}\" {secs}"));
        let mut desk = wide("winsta0\\winlogon");
        let si = STARTUPINFOW { cb: std::mem::size_of::<STARTUPINFOW>() as u32, lpDesktop: PWSTR(desk.as_mut_ptr()), ..Default::default() };
        let mut pi = PROCESS_INFORMATION::default();
        let wexe = wide(&exe);
        match CreateProcessAsUserW(Some(tok), PCWSTR(wexe.as_ptr()), Some(PWSTR(cmd.as_mut_ptr())), None, None, false, CREATE_NO_WINDOW, None, PCWSTR::null(), &si, &mut pi) {
            Ok(()) => { log.w(&format!("broker started pid {}", pi.dwProcessId)); let _ = CloseHandle(pi.hThread); let _ = CloseHandle(pi.hProcess); }
            Err(e) => log.w(&format!("CreateProcessAsUserW: {e}")),
        }
        let _ = CloseHandle(tok); let _ = CloseHandle(own);
    }
}

fn locked() -> Option<bool> {
    let (mut buf, mut n) = (PWSTR::null(), 0u32);
    // SAFETY: as in lockstate.rs; None when unknown.
    unsafe {
        if WTSQuerySessionInformationW(Some(WTS_CURRENT_SERVER_HANDLE), WTS_CURRENT_SESSION, WTSSessionInfoEx, &mut buf, &mut n).is_err() || buf.is_null() { return None; }
        let info = &*(buf.0 as *const WTSINFOEXW);
        let r = if n as usize >= std::mem::size_of::<WTSINFOEXW>() && info.Level == 1 { Some(info.Data.WTSInfoExLevel1.SessionFlags == 0) } else { None };
        WTSFreeMemory(buf.0 as *mut _);
        r
    }
}

fn desk_name(h: HDESK) -> String {
    let mut name = [0u16; 64];
    let mut need = 0u32;
    // SAFETY: sized buffer.
    unsafe { let _ = GetUserObjectInformationW(HANDLE(h.0), UOI_NAME, Some(name.as_mut_ptr() as *mut _), 128, Some(&mut need)); }
    let len = name.iter().position(|&c| c == 0).unwrap_or(64);
    String::from_utf16_lossy(&name[..len])
}

struct Cap { device: ID3D11Device, ctx: ID3D11DeviceContext, dupl: IDXGIOutputDuplication, w: u32, h: u32, staging: Option<ID3D11Texture2D> }

fn open_capture() -> Result<Cap, String> {
    // SAFETY: plain DXGI/D3D11 setup on the primary output (adapter of the output, as in main.rs).
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1().map_err(|e| format!("factory {e}"))?;
        let mut ai = 0;
        while let Ok(adapter) = factory.EnumAdapters1(ai) {
            let mut oi = 0;
            while let Ok(o) = adapter.EnumOutputs(oi) {
                let d = o.GetDesc().map_err(|e| format!("{e}"))?;
                if d.AttachedToDesktop.as_bool() && d.DesktopCoordinates.left == 0 && d.DesktopCoordinates.top == 0 {
                    let o1: IDXGIOutput1 = o.cast().map_err(|e| format!("{e}"))?;
                    let (mut device, mut ctx) = (None, None);
                    D3D11CreateDevice(&adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(), D3D11_CREATE_DEVICE_BGRA_SUPPORT, None, D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut ctx)).map_err(|e| format!("device {e}"))?;
                    let device = device.unwrap();
                    let dupl = o1.DuplicateOutput(&device).map_err(|e| format!("DuplicateOutput adapter {ai} output {oi}: {e}"))?;
                    let dd = dupl.GetDesc();
                    return Ok(Cap { device, ctx: ctx.unwrap(), dupl, w: dd.ModeDesc.Width, h: dd.ModeDesc.Height, staging: None });
                }
                oi += 1;
            }
            ai += 1;
        }
        Err("no primary output".into())
    }
}

/// One frame as an 8x-downscaled grey picture, or None on timeout. Err = duplication lost.
fn grab(c: &mut Cap, wait_ms: u32) -> Result<Option<(u32, u32, Vec<u8>)>, String> {
    // SAFETY: frame acquired and released in pairs; mapped memory read within its pitch.
    unsafe {
        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut res = None;
        match c.dupl.AcquireNextFrame(wait_ms, &mut info, &mut res) {
            Ok(()) => {}
            Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(None),
            Err(e) => return Err(format!("AcquireNextFrame: {e}")),
        }
        let tex: ID3D11Texture2D = res.unwrap().cast().map_err(|e| format!("{e}"))?;
        if c.staging.is_none() {
            let mut d = D3D11_TEXTURE2D_DESC::default();
            tex.GetDesc(&mut d);
            let sd = D3D11_TEXTURE2D_DESC { Width: d.Width, Height: d.Height, MipLevels: 1, ArraySize: 1, Format: d.Format, SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_STAGING, BindFlags: 0, CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32, MiscFlags: 0 };
            let mut s = None;
            c.device.CreateTexture2D(&sd, None, Some(&mut s)).map_err(|e| format!("staging {e}"))?;
            c.staging = s;
        }
        let st = c.staging.as_ref().unwrap();
        c.ctx.CopyResource(st, &tex);
        let _ = c.dupl.ReleaseFrame();
        let mut m = D3D11_MAPPED_SUBRESOURCE::default();
        c.ctx.Map(st, 0, D3D11_MAP_READ, 0, Some(&mut m)).map_err(|e| format!("map {e}"))?;
        let (ow, oh) = (c.w / 8, c.h / 8);
        let mut g = Vec::with_capacity((ow * oh) as usize);
        for y in 0..oh {
            let row = (m.pData as *const u8).add((y * 8) as usize * m.RowPitch as usize);
            for x in 0..ow {
                let p = row.add((x * 8 * 4) as usize);
                let (b, gg, r) = (*p as u32, *p.add(1) as u32, *p.add(2) as u32);
                g.push(((r * 3 + gg * 6 + b) / 10) as u8);
            }
        }
        c.ctx.Unmap(st, 0);
        Ok(Some((ow, oh, g)))
    }
}

fn save_bmp(path: &str, w: u32, h: u32, g: &[u8]) {
    let row = (w * 3 + 3) & !3;
    let size = 54 + row * h;
    let mut b = Vec::with_capacity(size as usize);
    b.extend_from_slice(b"BM"); b.extend_from_slice(&size.to_le_bytes()); b.extend_from_slice(&[0; 4]); b.extend_from_slice(&54u32.to_le_bytes());
    b.extend_from_slice(&40u32.to_le_bytes()); b.extend_from_slice(&(w as i32).to_le_bytes()); b.extend_from_slice(&(-(h as i32)).to_le_bytes());
    b.extend_from_slice(&1u16.to_le_bytes()); b.extend_from_slice(&24u16.to_le_bytes()); b.extend_from_slice(&[0; 24]);
    for y in 0..h { for x in 0..w { let v = g[(y * w + x) as usize]; b.extend_from_slice(&[v, v, v]); } for _ in 0..(row - w * 3) { b.push(0); } }
    let _ = std::fs::write(path, b);
}

fn mean(g: &[u8]) -> f64 { g.iter().map(|&v| v as f64).sum::<f64>() / g.len().max(1) as f64 }
fn diff(a: &[u8], b: &[u8]) -> f64 { if a.len() != b.len() { return 255.0 } a.iter().zip(b).map(|(&x, &y)| (x as f64 - y as f64).abs()).sum::<f64>() / a.len().max(1) as f64 }

fn key(vk: u16, up: bool) -> INPUT {
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: 0, dwFlags: if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) }, time: 0, dwExtraInfo: 0 } } }
}

fn broker(out: &str, secs: u64) {
    let mut log = Log::new(&format!("{out}\\broker.log"));
    log.w(&format!("broker: {}", whoami()));
    let end = Instant::now() + Duration::from_secs(secs);
    let mut cur_desk = String::new();
    let mut cap: Option<Cap> = None;
    let mut last_lock: Option<Option<bool>> = None;
    let mut was_locked = false;
    let mut unlocked_at: Option<Instant> = None;
    let mut switch_at: Option<Instant> = None;
    let mut first_frame_logged = false;
    let mut space_state = 0u8; // 0 waiting, 1 armed at t, 2 done
    let mut space_at = Instant::now();
    let mut before: Vec<u8> = Vec::new();
    let mut saved = 0u32;
    let mut frames = 0u64;
    let mut desk_saved = false;
    let mut frames_at_step = 0u64;
    let mut last: Option<(u32, u32, Vec<u8>)> = None;
    while Instant::now() < end {
        let lk = locked();
        if last_lock != Some(lk) { log.w(&format!("lock state: {lk:?}")); last_lock = Some(lk); }
        if lk == Some(true) { was_locked = true; unlocked_at = None; }
        if was_locked && lk == Some(false) && unlocked_at.is_none() { unlocked_at = Some(Instant::now()); }
        if unlocked_at.is_some_and(|t| t.elapsed() > Duration::from_secs(5)) { log.w("unlocked for 5 s: done"); break; }
        // SAFETY: the input desktop handle is either kept as the thread desktop or closed.
        let name = unsafe {
            match OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_ACCESS_FLAGS(0x10000000) /* GENERIC_ALL */) {
                Ok(h) => {
                    let n = desk_name(h);
                    if n != cur_desk {
                        cap = None; // duplication belongs to the old desktop
                        match SetThreadDesktop(h) {
                            Ok(()) => { log.w(&format!("input desktop '{cur_desk}' -> '{n}' (thread switched)")); cur_desk = n.clone(); switch_at = Some(Instant::now()); first_frame_logged = false; desk_saved = false; }
                            Err(e) => { log.w(&format!("SetThreadDesktop('{n}'): {e}")); let _ = CloseDesktop(h); }
                        }
                    } else { let _ = CloseDesktop(h); }
                    n
                }
                Err(e) => { log.w(&format!("OpenInputDesktop: {e}")); String::new() }
            }
        };
        // Locked: the lock curtain (LockApp) is on "Default", the PIN box on "Winlogon": capture both.
        let secure = !name.is_empty() && (lk == Some(true) || !name.eq_ignore_ascii_case("Default"));
        if !secure { cap = None; last = None; std::thread::sleep(Duration::from_millis(250)); continue; }
        if cap.is_none() {
            match open_capture() {
                Ok(c) => { log.w(&format!("capture open on '{name}': {}x{}", c.w, c.h)); cap = Some(c); }
                Err(e) => { log.w(&format!("capture failed on '{name}': {e}")); std::thread::sleep(Duration::from_millis(250)); continue; }
            }
        }
        match grab(cap.as_mut().unwrap(), 250) {
            Err(e) => { log.w(&format!("{e} (re-opening)")); cap = None; continue; }
            Ok(None) => {}
            Ok(Some((w, h, g))) => {
                frames += 1;
                if !first_frame_logged {
                    first_frame_logged = true;
                    log.w(&format!("first frame on '{name}' {} ms after the switch, mean {:.1}", switch_at.map(|t| t.elapsed().as_millis()).unwrap_or(0), mean(&g)));
                }
                if !desk_saved && mean(&g) > 1.0 && saved < 12 {
                    desk_saved = true;
                    log.w(&format!("first non-black frame on '{name}' {} ms after the switch", switch_at.map(|t| t.elapsed().as_millis()).unwrap_or(0)));
                    save_bmp(&format!("{out}/frame{saved:02}-{name}.bmp"), w, h, &g); saved += 1;
                }
                last = Some((w, h, g));
            }
        }
        // The lock screen may send no new frames while nothing moves: the timers run on the last one.
        let Some((w, h, g)) = last.as_ref() else { continue };
        // Steps: Space on the lock curtain, then on the PIN box '1' (a PIN box ignores letters) (shows one dot, never submitted)
        // and Backspace (removes it). Each is checked by the picture change 1.5 s later.
        const STEPS: [(u16, &str, bool); 3] = [(0x20, "Space", false), (0x31, "1", true), (0x08, "Backspace", true)];
        if lk == Some(true) && space_state == 0 { space_state = 1; space_at = Instant::now() + Duration::from_secs(3); }
        let step = (space_state as usize).saturating_sub(1) / 2;
        if space_state % 2 == 1 && step < STEPS.len() && Instant::now() >= space_at && lk == Some(true) {
            let (vk, label, needs_logon) = STEPS[step];
            if !needs_logon || name.eq_ignore_ascii_case("Winlogon") {
                before = g.clone();
                frames_at_step = frames;
                let ins = [key(vk, false), key(vk, true)];
                // SAFETY: two well-formed keyboard inputs.
                let n = unsafe { SendInput(&ins, std::mem::size_of::<INPUT>() as i32) };
                log.w(&format!("{label} sent on '{name}': SendInput -> {n}/2 (last error {:?})", if n == 2 { None } else { Some(windows::core::Error::from_thread()) }));
                space_state += 1; space_at = Instant::now();
            }
        } else if space_state % 2 == 0 && space_state > 0 && step < STEPS.len() && space_at.elapsed() > Duration::from_millis(1500) {
            let d = diff(&before, g);
            log.w(&format!("picture change 1.5 s after {}: mean abs diff {d:.2} on '{name}', {} new frames", STEPS[step].1, frames - frames_at_step));
            if saved < 12 { save_bmp(&format!("{out}/frame{saved:02}-after-{}.bmp", STEPS[step].1), *w, *h, g); saved += 1; }
            space_state += 1; space_at = Instant::now() + Duration::from_secs(2);
            if space_state as usize > STEPS.len() * 2 { log.w("input steps done: unlock now"); }
        }
    }
    let mut s = String::new();
    let _ = write!(s, "end: {frames} secure-desktop frames, {saved} saved");
    log.w(&s);
}
