//! Shared pieces: where the files live, the log, and the state of a session.
pub mod broker;
pub mod service;
pub mod setup;

use std::io::Write as _;
use std::path::{Path, PathBuf};
use windows::core::PWSTR;
use windows::Win32::System::RemoteDesktop::*;

pub const EXE_NAME: &str = "pygg-sync-desk-svc.exe";

/// `<Program Files>\Pygg Sync\Desk`: only administrators and SYSTEM can write there. Program Files
/// comes from the known-folder API, never from environment variables (Codex U2 review).
pub fn install_dir() -> PathBuf {
    use windows::Win32::UI::Shell::{FOLDERID_ProgramFiles, SHGetKnownFolderPath, KF_FLAG_DEFAULT};
    // SAFETY: Windows allocates the string; it is copied, then freed.
    let pf = unsafe {
        match SHGetKnownFolderPath(&FOLDERID_ProgramFiles, KF_FLAG_DEFAULT, None) {
            Ok(p) => { let s = p.to_string().unwrap_or_default(); windows::Win32::System::Com::CoTaskMemFree(Some(p.0 as *const _)); s }
            Err(_) => String::new(),
        }
    };
    let pf = if pf.is_empty() { r"C:\Program Files".to_string() } else { pf };
    PathBuf::from(pf).join("Pygg Sync").join("Desk")
}

pub fn allowlist_path() -> PathBuf { install_dir().join("unlock.json") }

/// False when `p` or one of the two folders above it is a link or junction (reparse point).
pub fn no_reparse(p: &Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    let mut cur = Some(p);
    for _ in 0..3 {
        let Some(c) = cur else { break };
        if let Ok(m) = std::fs::symlink_metadata(c) { if m.file_attributes() & 0x400 != 0 { return false; } }
        cur = c.parent();
    }
    true
}

pub fn wide(s: &str) -> Vec<u16> { s.encode_utf16().chain(Some(0)).collect() }

/// Appends one line to `<install dir>\<name>.log` (kept under 1 MB). Never holds key strokes.
pub fn log(name: &str, line: &str) {
    let path = install_dir().join(format!("{name}.log"));
    if std::fs::metadata(&path).map(|m| m.len() > 1 << 20).unwrap_or(false) { let _ = std::fs::remove_file(&path); }
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{} {line}", desk_secure::now_ms());
    }
}

/// This process's session id.
pub fn own_session() -> u32 {
    let mut s = u32::MAX;
    // SAFETY: plain query.
    unsafe { let _ = ProcessIdToSessionId(windows::Win32::System::Threading::GetCurrentProcessId(), &mut s); }
    s
}

/// Whether `session` (a real id, not WTS_CURRENT_SESSION) is locked (Windows 10 and later). None when
/// unknown: callers treat that as "no".
pub fn session_locked(session: u32) -> Option<bool> {
    let (mut buf, mut n) = (PWSTR::null(), 0u32);
    // SAFETY: Windows allocates the buffer and reports its size; read only when it holds a whole
    // WTSINFOEXW at level 1, then freed.
    unsafe {
        if WTSQuerySessionInformationW(Some(WTS_CURRENT_SERVER_HANDLE), session, WTSSessionInfoEx, &mut buf, &mut n).is_err() || buf.is_null() { return None; }
        let info = &*(buf.0 as *const WTSINFOEXW);
        let r = if n as usize >= std::mem::size_of::<WTSINFOEXW>() && info.Level == 1 && info.Data.WTSInfoExLevel1.SessionId == session {
            match info.Data.WTSInfoExLevel1.SessionFlags { 0 => Some(true), 1 => Some(false), _ => None }
        } else { None };
        WTSFreeMemory(buf.0 as *mut _);
        r
    }
}

/// Who is signed in to `session` (domain\name); "" when unknown.
pub fn session_user(session: u32) -> String {
    let q = |class: WTS_INFO_CLASS| -> String {
        let (mut buf, mut n) = (PWSTR::null(), 0u32);
        // SAFETY: Windows allocates the buffer; it is copied, then freed.
        unsafe {
            if WTSQuerySessionInformationW(Some(WTS_CURRENT_SERVER_HANDLE), session, class, &mut buf, &mut n).is_err() || buf.is_null() { return String::new(); }
            let s = buf.to_string().unwrap_or_default();
            WTSFreeMemory(buf.0 as *mut _);
            s
        }
    };
    let (d, u) = (q(WTSDomainName), q(WTSUserName));
    if u.is_empty() { String::new() } else { format!("{d}\\{u}") }
}
