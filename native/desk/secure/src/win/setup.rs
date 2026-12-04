//! `install` / `uninstall`, run elevated by `pygg-sync desk unlock on|off`. Exit codes: 0 done,
//! 3 not elevated, 4 bad phone key, 5 failed (details in the setup log).
use super::*;
use desk_secure::*;
use std::time::{Duration, Instant};
use windows::core::PCWSTR;
use windows::Win32::System::Services::*;

fn fail(code: i32, msg: &str) -> i32 { eprintln!("{msg}"); log("setup", msg); code }

fn read_list() -> Vec<String> {
    std::fs::read_to_string(allowlist_path()).ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v["phones"].as_array().map(|a| a.iter().filter_map(|p| p.as_str().map(str::to_string)).collect()))
        .unwrap_or_default()
}

fn write_list(list: &[String]) -> std::io::Result<()> {
    let tmp = allowlist_path().with_extension("json.new");
    std::fs::write(&tmp, serde_json::json!({ "phones": list }).to_string())?;
    std::fs::rename(&tmp, allowlist_path())
}

struct Scm(SC_HANDLE);
impl Drop for Scm { fn drop(&mut self) { unsafe { let _ = CloseServiceHandle(self.0); } } }

fn scm() -> Option<Scm> {
    // SAFETY: plain call; only administrators get full access.
    unsafe { OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_ALL_ACCESS).ok().map(Scm) }
}

fn open_service(m: &Scm) -> Option<Scm> {
    let n = wide(SERVICE_NAME);
    // SAFETY: the name outlives the call.
    unsafe { OpenServiceW(m.0, PCWSTR(n.as_ptr()), SERVICE_ALL_ACCESS).ok().map(Scm) }
}

fn stop(s: &Scm) {
    let mut st = SERVICE_STATUS::default();
    // SAFETY: s is an open service handle.
    unsafe {
        let _ = ControlService(s.0, SERVICE_CONTROL_STOP, &mut st);
        let t = Instant::now();
        while t.elapsed() < Duration::from_secs(15) {
            if QueryServiceStatus(s.0, &mut st).is_err() || st.dwCurrentState == SERVICE_STOPPED { break; }
            std::thread::sleep(Duration::from_millis(200));
        }
    }
}

pub fn install(phone: &str) -> i32 {
    let phone = phone.to_ascii_lowercase();
    if hex32(&phone).is_none() { return fail(4, "the phone key must be 64 hex characters"); }
    let Some(m) = scm() else { return fail(3, "run this as administrator") };
    let dir = install_dir();
    if let Err(e) = std::fs::create_dir_all(&dir) { return fail(5, &format!("create {}: {e}", dir.display())); }
    // Program Files' own permissions are inherited; a link or junction here would point elsewhere.
    if !no_reparse(&dir) { return fail(5, &format!("{} is a link or junction: refusing", dir.display())); }
    if let Some(s) = open_service(&m) { stop(&s); }
    let target = dir.join(EXE_NAME);
    let me = match std::env::current_exe() { Ok(p) => p, Err(e) => return fail(5, &format!("own path: {e}")) };
    if me != target {
        // The service may take a moment to let go of the old file.
        let mut copied = Err(std::io::Error::other("not tried"));
        for _ in 0..25 { copied = std::fs::copy(&me, &target); if copied.is_ok() { break } std::thread::sleep(Duration::from_millis(200)); }
        if let Err(e) = copied { return fail(5, &format!("copy to {}: {e}", target.display())); }
    }
    let mut list = read_list();
    if !list.contains(&phone) { list.push(phone.clone()); }
    if let Err(e) = write_list(&list) { return fail(5, &format!("write the allow list: {e}")); }

    let bin = wide(&format!("\"{}\" service", target.display()));
    let name = wide(SERVICE_NAME);
    let shown = wide("Pygg Sync desk unlock");
    // SAFETY: strings outlive the calls; handles are closed by Scm.
    let svc = unsafe {
        match open_service(&m) {
            Some(s) => {
                if let Err(e) = ChangeServiceConfigW(s.0, ENUM_SERVICE_TYPE(SERVICE_WIN32_OWN_PROCESS.0), SERVICE_AUTO_START, SERVICE_ERROR_NORMAL, PCWSTR(bin.as_ptr()), PCWSTR::null(), None, PCWSTR::null(), PCWSTR::null(), PCWSTR::null(), PCWSTR(shown.as_ptr())) {
                    return fail(5, &format!("ChangeServiceConfigW: {e}"));
                }
                s
            }
            None => match CreateServiceW(m.0, PCWSTR(name.as_ptr()), PCWSTR(shown.as_ptr()), SERVICE_ALL_ACCESS, SERVICE_WIN32_OWN_PROCESS, SERVICE_AUTO_START, SERVICE_ERROR_NORMAL,
                PCWSTR(bin.as_ptr()), PCWSTR::null(), None, PCWSTR::null(), PCWSTR::null(), PCWSTR::null()) {
                Ok(h) => Scm(h),
                Err(e) => return fail(5, &format!("CreateServiceW: {e}")),
            },
        }
    };
    // SAFETY: open service handle.
    if let Err(e) = unsafe { StartServiceW(svc.0, None) } {
        if e.code() != windows::Win32::Foundation::ERROR_SERVICE_ALREADY_RUNNING.to_hresult() { return fail(5, &format!("StartServiceW: {e}")); }
    }
    log("setup", &format!("installed; phone {}..., {} phone(s) allowed", &phone[..8], list.len()));
    println!("installed");
    0
}

pub fn uninstall(phone: Option<&str>) -> i32 {
    let Some(m) = scm() else { return fail(3, "run this as administrator") };
    if let Some(p) = phone {
        let p = p.to_ascii_lowercase();
        let list: Vec<String> = read_list().into_iter().filter(|x| *x != p).collect();
        if !list.is_empty() {
            if let Err(e) = write_list(&list) { return fail(5, &format!("write the allow list: {e}")); }
            log("setup", &format!("phone {}... removed, {} left", p.get(..8).unwrap_or(""), list.len()));
            println!("phone removed");
            return 0;
        }
    }
    if let Some(s) = open_service(&m) {
        stop(&s);
        // SAFETY: open service handle.
        if let Err(e) = unsafe { DeleteService(s.0) } { return fail(5, &format!("DeleteService: {e}")); }
    }
    let dir = install_dir();
    for _ in 0..25 {
        if !dir.exists() || std::fs::remove_dir_all(&dir).is_ok() { break; }
        std::thread::sleep(Duration::from_millis(200));
    }
    if dir.exists() { return fail(5, &format!("could not remove {}", dir.display())); }
    let _ = std::fs::remove_dir(dir.parent().unwrap_or(&dir)); // "Pygg Sync" if now empty
    println!("removed");
    0
}
