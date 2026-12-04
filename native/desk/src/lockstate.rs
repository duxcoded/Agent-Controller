//! Whether the PC can be seen and controlled right now (docs/remote-desktop/14). The helper runs
//! as an ordinary process in the user's session: it cannot capture the lock screen (the picture goes
//! black) or the secure desktop of an administrator prompt (UAC), and Windows drops its input there.
//! The phone gets message 133 on `ctl` when this changes: 0 = usable, 1 = locked, 2 = secure prompt.
//!
//! Locked: WTSSessionInfoEx's session flags (Windows 10 and later: 0 = locked, 1 = unlocked).
//! Secure prompt: the input desktop is not "Default" or cannot be opened from this session.

pub const USABLE: u8 = 0;
pub const LOCKED: u8 = 1;
pub const SECURE: u8 = 2;

#[cfg(windows)]
pub fn current() -> u8 {
    if locked() { LOCKED } else if !input_desktop_is_default() { SECURE } else { USABLE }
}
#[cfg(not(windows))]
pub fn current() -> u8 { USABLE }

#[cfg(windows)]
fn locked() -> bool {
    use windows::core::PWSTR;
    use windows::Win32::System::RemoteDesktop::{WTSFreeMemory, WTSQuerySessionInformationW, WTSSessionInfoEx, WTSINFOEXW, WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION};
    let (mut buf, mut n) = (PWSTR::null(), 0u32);
    // SAFETY: Windows allocates the buffer and reports its size; it is read only when it holds a
    // whole WTSINFOEXW at level 1, then freed.
    unsafe {
        if WTSQuerySessionInformationW(Some(WTS_CURRENT_SERVER_HANDLE), WTS_CURRENT_SESSION, WTSSessionInfoEx, &mut buf, &mut n).is_err() || buf.is_null() {
            return false; // unknown: do not claim a lock
        }
        let info = &*(buf.0 as *const WTSINFOEXW);
        let locked = n as usize >= std::mem::size_of::<WTSINFOEXW>() && info.Level == 1 && info.Data.WTSInfoExLevel1.SessionFlags == 0;
        WTSFreeMemory(buf.0 as *mut _);
        locked
    }
}

#[cfg(windows)]
fn input_desktop_is_default() -> bool {
    use windows::Win32::System::StationsAndDesktops::{CloseDesktop, GetUserObjectInformationW, OpenInputDesktop, DESKTOP_CONTROL_FLAGS, DESKTOP_READOBJECTS, UOI_NAME};
    // SAFETY: the handle is closed below; the name buffer is sized and its length checked.
    unsafe {
        let Ok(h) = OpenInputDesktop(DESKTOP_CONTROL_FLAGS(0), false, DESKTOP_READOBJECTS) else { return false };
        let mut name = [0u16; 64];
        let mut need = 0u32;
        let ok = GetUserObjectInformationW(windows::Win32::Foundation::HANDLE(h.0), UOI_NAME, Some(name.as_mut_ptr() as *mut _), (name.len() * 2) as u32, Some(&mut need)).is_ok();
        let _ = CloseDesktop(h);
        let len = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        !ok || String::from_utf16_lossy(&name[..len]).eq_ignore_ascii_case("Default")
    }
}

#[cfg(test)]
mod tests {
    /// Run on the PC while it is unlocked: `cargo test --no-default-features lockstate -- --ignored`.
    #[test]
    #[ignore = "depends on the PC's live state"]
    fn unlocked_now() { assert_eq!(super::current(), super::USABLE); }
}
