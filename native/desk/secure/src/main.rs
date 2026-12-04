//! `pygg-sync-desk-svc.exe` (docs/remote-desktop/17, U2): the only part of remote desktop that runs
//! as SYSTEM. One file, four modes:
//!
//! - `service`: run by the service manager (`PyggSyncDeskUnlock`, LocalSystem). Listens on
//!   [`desk_secure::SERVICE_PIPE`] for the console user's helper, gives it a challenge, and only when
//!   a phone key from `unlock.json` signed it **and the console session is locked** starts `broker`
//!   in that session with a private pipe whose other end it puts into the helper.
//! - `broker <frames handle> <input handle> <lease ms>`: SYSTEM in the console session on Winsta0. While the session is
//!   locked: follows the input desktop (lock curtain on "Default", PIN box on "Winlogon"), captures
//!   the primary display and sends frames to the helper, and applies the phone's input after parsing
//!   it again with the helper's own rules (input.rs). Never captures or types while unlocked. Ends
//!   when the lease runs out, the pipe closes, or the PC has been unlocked for 2 s.
//! - `install --phone <hex>` / `uninstall [--phone <hex>]`: run elevated (UAC on the PC) by
//!   `pygg-sync desk unlock on|off`. Files live in `%ProgramFiles%\Pygg Sync\Desk` (administrators
//!   only), including the allow list `unlock.json`.
#![cfg_attr(not(windows), allow(dead_code))]

#[cfg(not(windows))]
fn main() { eprintln!("Windows only"); std::process::exit(2); }

#[cfg(windows)]
#[path = "../../src/input.rs"]
#[allow(dead_code)]
mod input;
#[cfg(windows)]
mod focus { pub fn check_soon() {} }
#[cfg(windows)]
mod win;

#[cfg(windows)]
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let code = match a.get(1).map(String::as_str) {
        Some("service") => { win::service::run(); 0 }
        Some("broker") if a.len() == 5 => { win::broker::run(&a[2], &a[3], &a[4]); 0 }
        Some("install") if a.len() == 4 && a[2] == "--phone" => win::setup::install(&a[3]),
        Some("uninstall") if a.len() == 2 => win::setup::uninstall(None),
        Some("uninstall") if a.len() == 4 && a[2] == "--phone" => win::setup::uninstall(Some(&a[3])),
        _ => { eprintln!("usage: pygg-sync-desk-svc install --phone <hex> | uninstall [--phone <hex>]"); 2 }
    };
    std::process::exit(code);
}
