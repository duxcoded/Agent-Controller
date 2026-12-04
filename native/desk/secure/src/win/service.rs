//! The service: one narrow job, start the lock-screen broker for a phone that signed a fresh
//! challenge, and only while the console session is locked.
use super::*;
use desk_secure::*;
use std::fs::File;
use std::os::windows::io::FromRawHandle;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Duration;
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
use windows::Win32::Security::*;
use windows::Win32::Storage::FileSystem::*;
use windows::Win32::System::Pipes::*;
use windows::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId;
use windows::Win32::System::Services::*;
use windows::Win32::System::Threading::*;

static STOP: AtomicBool = AtomicBool::new(false);
static STATUS: Mutex<usize> = Mutex::new(0);
/// The running broker (process handle), at most one.
/// (generation, process handle): the generation tells a lease watcher whether the broker it watches is
/// still the current one (a handle value can be reused once closed).
static BROKER: Mutex<Option<(u64, usize)>> = Mutex::new(None);
static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
/// Held while a broker is replaced, so two granted requests cannot both start one.
static STARTING: Mutex<()> = Mutex::new(());
/// Every broker is in this job: when the service ends, so do they.
static JOB: Mutex<usize> = Mutex::new(0);
/// Requests being served (a local user could otherwise open any number and hold them).
static SERVING: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
const MAX_SERVING: usize = 4;
/// A request (hello, the phone's signature) must finish within this.
const REQUEST_DEADLINE: Duration = Duration::from_secs(75);
const HELLO_DEADLINE: Duration = Duration::from_secs(3);

/// Interactive users may read and write data, but not create instances of the pipe
/// (FILE_GENERIC_READ | FILE_WRITE_DATA = 0x12008b; FILE_APPEND_DATA would allow that).
const SERVICE_PIPE_SDDL: &str = "D:P(A;;GA;;;SY)(A;;0x12008b;;;IU)";

pub fn run() {
    let mut name = wide(SERVICE_NAME);
    let table = [
        SERVICE_TABLE_ENTRYW { lpServiceName: PWSTR(name.as_mut_ptr()), lpServiceProc: Some(service_main) },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    // SAFETY: the table and name outlive the dispatcher, which returns when the service stops.
    if let Err(e) = unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } { log("service", &format!("not started by the service manager: {e}")); }
}

fn set_state(state: SERVICE_STATUS_CURRENT_STATE) {
    let h = *STATUS.lock().unwrap();
    if h == 0 { return; }
    let st = SERVICE_STATUS { dwServiceType: SERVICE_WIN32_OWN_PROCESS, dwCurrentState: state,
        dwControlsAccepted: if state == SERVICE_RUNNING { SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN } else { 0 }, dwWaitHint: 3000, ..Default::default() };
    // SAFETY: h came from RegisterServiceCtrlHandlerExW.
    unsafe { let _ = SetServiceStatus(SERVICE_STATUS_HANDLE(h as *mut _), &st); }
}

unsafe extern "system" fn handler(ctrl: u32, _: u32, _: *mut core::ffi::c_void, _: *mut core::ffi::c_void) -> u32 {
    if ctrl == SERVICE_CONTROL_STOP || ctrl == SERVICE_CONTROL_SHUTDOWN {
        STOP.store(true, Ordering::SeqCst);
        set_state(SERVICE_STOP_PENDING);
    }
    NO_ERROR.0
}

unsafe extern "system" fn service_main(_argc: u32, _argv: *mut PWSTR) {
    let name = wide(SERVICE_NAME);
    match RegisterServiceCtrlHandlerExW(PCWSTR(name.as_ptr()), Some(handler), None) {
        Ok(h) => *STATUS.lock().unwrap() = h.0 as usize,
        Err(e) => { log("service", &format!("RegisterServiceCtrlHandlerExW: {e}")); return; }
    }
    set_state(SERVICE_RUNNING);
    let exe = std::env::current_exe().unwrap_or_default();
    if exe.parent() != Some(install_dir().as_path()) || !no_reparse(&exe) {
        log("service", &format!("refusing to run from {} (not {})", exe.display(), install_dir().display()));
    } else {
        log("service", "running");
        std::thread::spawn(listen);
    }
    while !STOP.load(Ordering::SeqCst) { std::thread::sleep(Duration::from_millis(250)); }
    // Under the same lock as starting one: no request can publish a broker after this.
    { let _one = STARTING.lock().unwrap(); stop_broker(); }
    log("service", "stopped");
    set_state(SERVICE_STOPPED);
}

fn security(sddl: &str, inherit: bool) -> Option<(SECURITY_ATTRIBUTES, PSECURITY_DESCRIPTOR)> {
    let w = wide(sddl);
    let mut sd = PSECURITY_DESCRIPTOR::default();
    // SAFETY: Windows allocates the descriptor; it is kept alive for the whole service (tiny, once per pipe).
    unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(PCWSTR(w.as_ptr()), SDDL_REVISION_1, &mut sd, None).ok()?; }
    Some((SECURITY_ATTRIBUTES { nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd.0, bInheritHandle: inherit.into() }, sd))
}

fn listen() {
    let Some((sa, _sd)) = security(SERVICE_PIPE_SDDL, false) else { log("service", "bad security descriptor"); return };
    let name = wide(SERVICE_PIPE);
    let mut first = true;
    while !STOP.load(Ordering::SeqCst) {
        let flags = if first { PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE } else { PIPE_ACCESS_DUPLEX };
        // SAFETY: name and security attributes outlive the call.
        let h = unsafe { CreateNamedPipeW(PCWSTR(name.as_ptr()), flags, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, PIPE_UNLIMITED_INSTANCES, 4096, 4096, 0, Some(&sa)) };
        if h.is_invalid() {
            // Someone else holds the name (or a transient error): try again later, never serve on a pipe we did not create first.
            log("service", &format!("CreateNamedPipeW failed ({:?}); retrying", unsafe { GetLastError() }));
            first = true;
            std::thread::sleep(Duration::from_secs(5));
            continue;
        }
        first = false;
        // SAFETY: h is the pipe instance created above.
        let connected = unsafe { ConnectNamedPipe(h, None).is_ok() || GetLastError() == ERROR_PIPE_CONNECTED };
        if !connected { unsafe { let _ = CloseHandle(h); } continue; }
        let raw = h.0 as usize;
        if SERVING.fetch_add(1, Ordering::SeqCst) >= MAX_SERVING {
            SERVING.fetch_sub(1, Ordering::SeqCst);
            // SAFETY: the instance is ours and unused.
            unsafe { let _ = DisconnectNamedPipe(h); let _ = CloseHandle(h); }
            continue;
        }
        let done = std::sync::Arc::new(AtomicBool::new(false));
        let hello = std::sync::Arc::new(AtomicBool::new(false));
        let (done2, hello2) = (done.clone(), hello.clone());
        let worker = std::thread::spawn(move || {
            // SAFETY: this thread owns the connected instance.
            let pipe = unsafe { File::from_raw_handle(raw as *mut _) };
            let reason = serve(pipe, &hello2);
            if let Err(r) = reason { log("service", &format!("request ended: {r}")); }
            done2.store(true, Ordering::SeqCst);
            SERVING.fetch_sub(1, Ordering::SeqCst);
        });
        // A client that stalls has its blocking read cancelled at the deadline.
        std::thread::spawn(move || {
            use std::os::windows::io::AsRawHandle;
            let t = std::time::Instant::now();
            // A client says hello at once or is dropped; then it has until the phone's deadline.
            while t.elapsed() < REQUEST_DEADLINE && !done.load(Ordering::SeqCst)
                && (hello.load(Ordering::SeqCst) || t.elapsed() < HELLO_DEADLINE) { std::thread::sleep(Duration::from_millis(100)); }
            // SAFETY: the join handle keeps the thread handle valid until `worker` is dropped below.
            if !done.load(Ordering::SeqCst) { unsafe { let _ = windows::Win32::System::IO::CancelSynchronousIo(HANDLE(worker.as_raw_handle())); } }
            let _ = worker.join();
        });
    }
}

fn deny(pipe: &mut File, why: u8, text: &str) -> Result<(), String> {
    let _ = write_msg(pipe, DENIED, &[why]);
    Err(text.into())
}

fn serve(mut pipe: File, hello: &AtomicBool) -> Result<(), String> {
    use std::os::windows::io::AsRawHandle;
    let h = HANDLE(pipe.as_raw_handle());
    match read_msg(&mut pipe, 16) { Ok((HELLO, _)) => hello.store(true, Ordering::SeqCst), _ => return Err("no hello".into()) }
    let (mut client_session, mut client_pid) = (u32::MAX, 0u32);
    // SAFETY: h is the connected pipe.
    unsafe {
        if GetNamedPipeClientSessionId(h, &mut client_session).is_err() || GetNamedPipeClientProcessId(h, &mut client_pid).is_err() { return deny(&mut pipe, DENIED_OTHER, "client unknown"); }
    }
    // SAFETY: plain query.
    let console = unsafe { WTSGetActiveConsoleSessionId() };
    if client_session != console || console == u32::MAX { return deny(&mut pipe, DENIED_OTHER, &format!("client session {client_session} is not the console ({console})")); }
    let mut nonce = [0u8; 32];
    if getrandom::getrandom(&mut nonce).is_err() { return deny(&mut pipe, DENIED_OTHER, "no randomness"); }
    let c = Challenge { nonce, session: console, expires_ms: now_ms() + CHALLENGE_MS };
    write_msg(&mut pipe, CHALLENGE, &c.encode()).map_err(|e| e.to_string())?;
    let sig = match read_msg(&mut pipe, 128) { Ok((AUTH, s)) => s, _ => return Err("no answer to the challenge".into()) };
    if now_ms() > c.expires_ms { return deny(&mut pipe, DENIED_EXPIRED, "challenge expired"); }
    let allowed = std::fs::read_to_string(allowlist_path()).map(|s| parse_allowlist(&s)).unwrap_or_default();
    let Some(phone) = verify_any(&allowed, &c, &sig) else { return deny(&mut pipe, DENIED_NOT_ALLOWED, "signature from no allowed phone") };
    let phone_short: String = phone[..4].iter().map(|b| format!("{b:02x}")).collect();
    if super::session_locked(console) != Some(true) { return deny(&mut pipe, DENIED_NOT_LOCKED, &format!("phone {phone_short}: session {console} is not locked")); }
    let handle_in_helper = {
        let _one = STARTING.lock().unwrap();
        if STOP.load(Ordering::SeqCst) { return deny(&mut pipe, DENIED_OTHER, "service stopping"); }
        stop_broker();
        match start_broker(console, client_pid) {
            Ok(v) => v,
            Err(e) => return deny(&mut pipe, DENIED_OTHER, &format!("phone {phone_short}: broker not started: {e}")),
        }
    };
    let mut ok = handle_in_helper.0.to_le_bytes().to_vec();
    ok.extend_from_slice(&handle_in_helper.1.to_le_bytes());
    ok.extend_from_slice(&LEASE_MS.to_le_bytes());
    write_msg(&mut pipe, GRANTED, &ok).map_err(|e| e.to_string())?;
    log("service", &format!("granted: phone {phone_short}, session {console}, helper pid {client_pid}, lease {} s", LEASE_MS / 1000));
    // SAFETY: let the helper read the answer before the instance is closed (dropping `pipe`).
    unsafe { let _ = FlushFileBuffers(h); }
    Ok(())
}

fn stop_broker() {
    if let Some((_, p)) = BROKER.lock().unwrap().take() {
        // SAFETY: the handle is ours; terminating an exited process is harmless.
        unsafe { let _ = TerminateProcess(HANDLE(p as *mut _), 0); let _ = CloseHandle(HANDLE(p as *mut _)); }
    }
}

/// Puts `p` in the service's kill-on-close job (created once).
fn in_job(p: HANDLE) -> bool {
    use windows::Win32::System::JobObjects::*;
    let mut j = JOB.lock().unwrap();
    // SAFETY: the job handle lives as long as the service; the limit structure is fully initialised.
    unsafe {
        if *j == 0 {
            let Ok(h) = CreateJobObjectW(None, PCWSTR::null()) else { return false };
            let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if SetInformationJobObject(h, JobObjectExtendedLimitInformation, &info as *const _ as *const _, std::mem::size_of_val(&info) as u32).is_err() { let _ = CloseHandle(h); return false; }
            *j = h.0 as usize;
        }
        AssignProcessToJobObject(HANDLE(*j as *mut _), p).is_ok()
    }
}

/// One private pipe: (server end for the broker, client end for the helper). Only SYSTEM may open it,
/// it has one instance, and the service connects both ends itself before anyone else can.
unsafe fn make_pair(sa: &SECURITY_ATTRIBUTES) -> Result<(HANDLE, HANDLE), String> {
    let mut rnd = [0u8; 16];
    getrandom::getrandom(&mut rnd).map_err(|e| e.to_string())?;
    let name = format!(r"\\.\pipe\pygg-sync-desk-broker-{}", rnd.iter().map(|b| format!("{b:02x}")).collect::<String>());
    let wname = wide(&name);
    let server = CreateNamedPipeW(PCWSTR(wname.as_ptr()), PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 1 << 20, 1 << 20, 0, Some(sa));
    if server.is_invalid() { return Err(format!("broker pipe: {:?}", GetLastError())); }
    match CreateFileW(PCWSTR(wname.as_ptr()), (GENERIC_READ | GENERIC_WRITE).0, FILE_SHARE_NONE, None, OPEN_EXISTING, FILE_FLAGS_AND_ATTRIBUTES(0), None) {
        Ok(c) => { let _ = ConnectNamedPipe(server, None); Ok((server, c)) } // already connected: ERROR_PIPE_CONNECTED
        Err(e) => { let _ = CloseHandle(server); Err(format!("broker pipe client: {e}")) }
    }
}

/// Starts the broker in `session` with two private pipes (frames to the helper, input from it: a
/// synchronous pipe handle cannot read and write at the same time), and returns the helper's ends,
/// duplicated into `helper_pid`: (frames, input).
fn start_broker(session: u32, helper_pid: u32) -> Result<(u64, u64), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let (sa, _sd) = security("D:P(A;;GA;;;SY)", true).ok_or("security descriptor")?;
    // SAFETY: handles are closed on every path below; strings and structures outlive the calls.
    unsafe {
        let (fs, fc) = make_pair(&sa)?;
        let (is, ic) = match make_pair(&sa) { Ok(p) => p, Err(e) => { let _ = CloseHandle(fs); let _ = CloseHandle(fc); return Err(e); } };
        let all = [fs, fc, is, ic];
        let done = |e: String| -> Result<(u64, u64), String> { for h in all { let _ = CloseHandle(h); } Err(e) };

        // SYSTEM token placed in the console session.
        let mut own = HANDLE::default();
        if let Err(e) = OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &mut own) { return done(format!("OpenProcessToken: {e}")); }
        let mut tok = HANDLE::default();
        let r = DuplicateTokenEx(own, TOKEN_ALL_ACCESS, None, SecurityImpersonation, TokenPrimary, &mut tok);
        let _ = CloseHandle(own);
        if let Err(e) = r { return done(format!("DuplicateTokenEx: {e}")); }
        if let Err(e) = SetTokenInformation(tok, TokenSessionId, &session as *const u32 as *const _, 4) { let _ = CloseHandle(tok); return done(format!("SetTokenInformation: {e}")); }

        // Only the two server ends are inherited.
        let mut size = 0usize;
        let _ = InitializeProcThreadAttributeList(None, 1, None, &mut size);
        let mut buf = vec![0u8; size];
        let list = LPPROC_THREAD_ATTRIBUTE_LIST(buf.as_mut_ptr() as *mut _);
        if let Err(e) = InitializeProcThreadAttributeList(Some(list), 1, None, &mut size) { let _ = CloseHandle(tok); return done(format!("attribute list: {e}")); }
        let inherit = [fs, is];
        if let Err(e) = UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize, Some(inherit.as_ptr() as *const _), std::mem::size_of_val(&inherit), None, None) {
            DeleteProcThreadAttributeList(list); let _ = CloseHandle(tok); return done(format!("handle list: {e}"));
        }
        let mut desk = wide("winsta0\\winlogon");
        let mut si = STARTUPINFOEXW::default();
        si.StartupInfo.cb = std::mem::size_of::<STARTUPINFOEXW>() as u32;
        si.StartupInfo.lpDesktop = PWSTR(desk.as_mut_ptr());
        si.lpAttributeList = list;
        let wexe = wide(&exe.display().to_string());
        let mut cmd = wide(&format!("\"{}\" broker {} {} {}", exe.display(), fs.0 as usize, is.0 as usize, LEASE_MS));
        let mut pi = PROCESS_INFORMATION::default();
        let r = CreateProcessAsUserW(Some(tok), PCWSTR(wexe.as_ptr()), Some(PWSTR(cmd.as_mut_ptr())), None, None, true,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_SUSPENDED, None, PCWSTR::null(), &si.StartupInfo, &mut pi);
        DeleteProcThreadAttributeList(list);
        let _ = CloseHandle(tok);
        if let Err(e) = r { return done(format!("CreateProcessAsUserW: {e}")); }
        if !in_job(pi.hProcess) {
            let _ = TerminateProcess(pi.hProcess, 0);
            let _ = CloseHandle(pi.hThread); let _ = CloseHandle(pi.hProcess);
            return done("job object".into());
        }
        ResumeThread(pi.hThread);
        let _ = CloseHandle(pi.hThread);
        let _ = CloseHandle(fs);
        let _ = CloseHandle(is);
        let generation = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        // The watcher has its own handle to the process, so closing the published one never leaves it
        // waiting on a closed (or reused) handle.
        let mut mine = HANDLE::default();
        let watch = DuplicateHandle(GetCurrentProcess(), pi.hProcess, GetCurrentProcess(), &mut mine, 0, false, DUPLICATE_SAME_ACCESS).is_ok();
        *BROKER.lock().unwrap() = Some((generation, pi.hProcess.0 as usize));
        if watch {
            let mine = mine.0 as usize;
            std::thread::spawn(move || {
                // The lease, enforced here too in case the broker does not end itself.
                if WaitForSingleObject(HANDLE(mine as *mut _), LEASE_MS + 5000) == WAIT_TIMEOUT {
                    let mut b = BROKER.lock().unwrap();
                    if b.is_some_and(|(g, _)| g == generation) {
                        let _ = TerminateProcess(HANDLE(mine as *mut _), 0);
                        if let Some((_, p)) = b.take() { let _ = CloseHandle(HANDLE(p as *mut _)); }
                        log("service", "broker ended at the lease");
                    }
                }
                let _ = CloseHandle(HANDLE(mine as *mut _));
            });
        }

        // The client ends go to the helper and nowhere else.
        let helper = match OpenProcess(PROCESS_DUP_HANDLE, false, helper_pid) {
            Ok(p) => p,
            Err(e) => { let _ = CloseHandle(fc); let _ = CloseHandle(ic); stop_broker(); return Err(format!("OpenProcess(helper): {e}")); }
        };
        let (mut f_out, mut i_out) = (HANDLE::default(), HANDLE::default());
        let r1 = DuplicateHandle(GetCurrentProcess(), fc, helper, &mut f_out, 0, false, DUPLICATE_SAME_ACCESS | DUPLICATE_CLOSE_SOURCE);
        let r2 = DuplicateHandle(GetCurrentProcess(), ic, helper, &mut i_out, 0, false, DUPLICATE_SAME_ACCESS | DUPLICATE_CLOSE_SOURCE);
        let _ = CloseHandle(helper);
        if let Err(e) = r1.and(r2) { stop_broker(); return Err(format!("DuplicateHandle: {e}")); }
        Ok((f_out.0 as usize as u64, i_out.0 as usize as u64))
    }
}
