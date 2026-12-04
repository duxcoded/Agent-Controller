//! R1d-2: str0m WebRTC receiver on Android, driven from Java over JNI.
//!
//! Java side (`vn.inviv.pyggsync.desktest.RtcReceiver`):
//!   nativeStart(signalHostPort, localIp) -> 0 ok / <0 error
//!   nativeNext(byte[] buf, long[] meta) -> length of the next H.264 access unit (Annex-B),
//!       0 on timeout (1 s), -1 when the session ended, -(needed) if `buf` is too small.
//!       meta[0] = RTP time (90 kHz), meta[1] = CLOCK_MONOTONIC ns when str0m emitted the frame
//!       (same clock as Java's System.nanoTime), meta[2] = 1 if str0m saw a gap before it.
//!   nativeStop()
//! One thread owns `Rtc`, the UDP socket and the timers (Codex R1d review). Frames go to Java through a
//! bounded queue; if Java falls behind, the newest data wins only at an IDR boundary: we drop the queue and
//! request a keyframe instead of feeding a broken P-frame chain to the decoder.

use anyhow::{anyhow, bail, Context, Result};
use jni::objects::{JByteArray, JClass, JLongArray, JString};
use jni::sys::jint;
use jni::JNIEnv;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use str0m::change::SdpAnswer;
use str0m::media::{Direction, KeyframeRequestKind, MediaKind, Mid};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};

mod sps;
use sps::sps_size;

struct Au {
    data: Vec<u8>,
    rtp: u64,
    mono_ns: i64,
    gap: bool,
}

/// Shared between the receive thread and JNI calls. JNI calls clone the Arc and release the global lock
/// at once, so a 1 s wait in nativeNext never blocks nativeStop (Codex R1d-2 review).
struct Shared {
    frames: Mutex<Receiver<Au>>,
    /// AU taken from the queue but too big for Java's buffer: handed out on the next call, not lost.
    pending: Mutex<Option<Au>>,
    stop: AtomicBool,
    /// Java missed an AU (no decoder input buffer): drop until the next IDR and ask for one.
    want_idr: AtomicBool,
    /// For the app's status chip.
    state: Mutex<State>,
    /// Phone -> PC on the data channels (docs/remote-desktop/14): `ctl` keeps order (bounded),
    /// `move` keeps only the newest position.
    ctl_out: Mutex<std::collections::VecDeque<Vec<u8>>>,
    move_out: Mutex<Option<Vec<u8>>>,
    /// PC -> phone: the display list (JSON) and the pointer.
    displays: Mutex<String>,
    /// The pointer's shape (message 131 without its type byte) and how many arrived.
    shape: Mutex<(Vec<u8>, u64)>,
    /// Unlocking (docs/remote-desktop/17): the newest 134 (challenge) or 135 (result) message, whole,
    /// and how many arrived.
    unlock: Mutex<(Vec<u8>, u64)>,
}
#[derive(Default, Clone)]
struct State { connected: bool, closed: bool, path: &'static str, frames: u64, cursor: (u16, u16, bool), channels: bool,
    /// Message 132: whether the PC's focused element takes text, and how many results arrived.
    text_focus: (bool, u64),
    /// Message 133: 0 usable, 1 locked, 2 administrator prompt (secure desktop).
    pc_state: u8 }

/// Messages the app may queue on `ctl` before the oldest is dropped (a release is never dropped).
const CTL_QUEUE: usize = 256;

static SESSION: Mutex<Option<Arc<Shared>>> = Mutex::new(None);

/// Conceal mode (Codex R1d-2c review, A/B): after a gap keep feeding the complete AUs that follow and ask for
/// an IDR (PLI every 150 ms until one arrives), instead of dropping everything until the IDR.
static CONCEAL: AtomicBool = AtomicBool::new(false);

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeSetConceal(_env: JNIEnv, _c: JClass, on: jni::sys::jboolean) {
    CONCEAL.store(on != 0, Ordering::Relaxed);
}

/// True if the Annex-B access unit contains an IDR slice (NAL type 5).
/// R1d-2e: an SEI NAL whose first message is a recovery point (payload type 6): the start of an intra refresh.
fn has_recovery_point(au: &[u8]) -> bool {
    let mut i = 0;
    while i + 3 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && (au[i + 2] == 1 || (au[i + 2] == 0 && au[i + 3] == 1)) {
            let h = if au[i + 2] == 1 { i + 3 } else { i + 4 };
            if h + 1 < au.len() && au[h] & 0x1f == 6 && au[h + 1] == 6 { return true; }
            i = h;
        } else {
            i += 1;
        }
    }
    false
}

fn has_idr(au: &[u8]) -> bool {
    let mut i = 0;
    while i + 3 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && (au[i + 2] == 1 || (au[i + 2] == 0 && au[i + 3] == 1)) {
            let h = if au[i + 2] == 1 { i + 3 } else { i + 4 };
            if h < au.len() && au[h] & 0x1f == 5 { return true; }
            i = h;
        } else {
            i += 1;
        }
    }
    false
}

fn mono_ns() -> i64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: valid out-pointer, CLOCK_MONOTONIC always exists on Android.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    ts.tv_sec as i64 * 1_000_000_000 + ts.tv_nsec as i64
}

#[link(name = "log")]
extern "C" {
    fn __android_log_write(prio: i32, tag: *const std::ffi::c_char, text: *const std::ffi::c_char) -> i32;
}

/// Android logcat, tag R1D (`adb logcat -s R1D:*`).
fn log(msg: &str) {
    let text = std::ffi::CString::new(msg.replace('\0', " ")).unwrap_or_default();
    // SAFETY: both pointers are valid NUL-terminated strings for the duration of the call.
    unsafe { __android_log_write(4, c"R1D".as_ptr(), text.as_ptr()); }
}

/// R1d-3a: STUN servers ("host:port,...") for server-reflexive candidates; empty = host candidates only.
static STUN: Mutex<String> = Mutex::new(String::new());

/// R1d-3a: TURN server, short-lived credentials, relay-only flag (set before nativeStart; never logged).
static TURN: Mutex<Option<(String, String, String, bool)>> = Mutex::new(None);

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeSetTurn(
    mut env: JNIEnv, _c: JClass, server: JString, user: JString, pass: JString, relay_only: jni::sys::jboolean,
) {
    let get = |env: &mut JNIEnv, s: &JString| -> String { env.get_string(s).map(|v| v.into()).unwrap_or_default() };
    let (s, u, p) = (get(&mut env, &server), get(&mut env, &user), get(&mut env, &pass));
    *TURN.lock().unwrap() = if s.is_empty() { None } else { Some((s, u, p, relay_only != 0)) };
}

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeSetStun(mut env: JNIEnv, _c: JClass, servers: JString) {
    if let Ok(s) = env.get_string(&servers) { *STUN.lock().unwrap() = s.into(); }
}

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeStart(
    mut env: JNIEnv, _c: JClass, signal: JString, local_ip: JString,
) -> jint {
    let res = (|| -> Result<()> {
        let signal: String = env.get_string(&signal)?.into();
        let local_ip: String = env.get_string(&local_ip)?.into();
        start(&signal, &local_ip)
    })();
    match res {
        Ok(()) => 0,
        Err(e) => {
            let _ = env.throw_new("java/lang/IllegalStateException", format!("{e:#}"));
            -1
        }
    }
}

fn netlog(m: &str) { log(m) }

/// Sockets, candidates and the offer, before the answer (R1d-3b: the app prepares this when the
/// screen opens, signs the offer in Dart and hands back a checked answer).
struct Prepared { rtc: Rtc, socket: netpath::Transport, mid: Mid, pending: str0m::change::SdpPendingOffer, local: String, turn_host: Option<String> }
static PREPARED: Mutex<Option<(i64, Prepared)>> = Mutex::new(None);
/// Each prepared offer gets a new handle; accept and stop name it, so a late answer or an old stop
/// cannot touch a newer session (Codex round 10).
static GENERATION: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);
static CURRENT_GEN: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);

fn prepare(local_ip: &str, stun: Vec<String>, turn: Option<(String, String, String, bool)>) -> Result<(Prepared, String)> {
    netpath::set_logger(netlog);
    str0m::crypto::from_feature_flags().install_process_default();
    let cfg = RtcConfig::new().clear_codecs().enable_h264(true);
    // The PC signs the answer's DTLS fingerprint; str0m must refuse any other certificate.
    if !cfg.fingerprint_verification() { bail!("DTLS fingerprint verification is off"); }
    let mut rtc = cfg.build(Instant::now());
    // R1d-3a: "auto" = a socket on every usable interface (VPN/tun skipped), else only that address.
    // "auto+tun": also bind on VPN interfaces (a full-tunnel VPN routes every socket through tun0 anyway).
    let filter = match local_ip {
        "auto" => netpath::Filter::default(),
        "auto+tun" => netpath::Filter { include_tunnels: true, ..Default::default() },
        ip => netpath::Filter { only: vec![ip.parse()?], ..Default::default() },
    };
    let mut socket = netpath::Transport::bind(&filter).context("bind UDP")?;
    let relay_only = turn.as_ref().is_some_and(|t| t.3);
    // R1d-3b: STUN and TURN at the same time; the TURN server also answers STUN.
    let mut stun = stun;
    if stun.is_empty() { if let Some((s, _, _, _)) = &turn { stun.push(s.clone()); } }
    let t0 = Instant::now();
    let wait = Duration::from_millis(if turn.is_some() { 3000 } else if stun.is_empty() { 0 } else { 500 });
    let (cands, relayed) = socket.gather_with_turn(&stun, turn.as_ref().map(|(s, u, p, _)| (s.as_str(), u.as_str(), p.as_str())), wait);
    match relayed {
        Some((r, base)) => {
            log(&format!("relay candidate {r} (base {base}, {} ms)", t0.elapsed().as_millis()));
            if let Ok(c) = Candidate::relayed(r, base, "udp") { rtc.add_local_candidate(c); }
        }
        None if turn.is_some() => log("TURN allocation failed"),
        None => {}
    }
    for (name, a) in cands.host.iter().filter(|_| !relay_only) {
        if let Ok(c) = Candidate::host(*a, "udp") { rtc.add_local_candidate(c); log(&format!("host candidate {a} ({name})")); }
    }
    for (m, base, server) in cands.srflx.iter().filter(|_| !relay_only) {
        if let Ok(c) = Candidate::server_reflexive(*m, *base, "udp") { rtc.add_local_candidate(c); log(&format!("srflx candidate {m} (base {base}, via {server})")); }
    }
    let local = cands.host.iter().map(|(_, a)| a.to_string()).collect::<Vec<_>>().join(", ");
    let mut api = rtc.sdp_api();
    let mid = api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    // Every session has the two data channels; the PC decides from the grant what they may do.
    api.add_channel_with_config(str0m::channel::ChannelConfig { label: "ctl".into(), ordered: true, reliability: str0m::channel::Reliability::Reliable, negotiated: None, protocol: String::new() });
    api.add_channel_with_config(str0m::channel::ChannelConfig { label: "move".into(), ordered: false, reliability: str0m::channel::Reliability::MaxRetransmits { retransmits: 0 }, negotiated: None, protocol: String::new() });
    let (offer, pending) = api.apply().ok_or_else(|| anyhow!("no offer"))?;
    let offer_sdp = offer.to_sdp_string();
    let turn_host = turn.as_ref().and_then(|(s, _, _, _)| s.rsplit_once(':').map(|(h, _)| h.to_string()));
    Ok((Prepared { rtc, socket, mid, pending, local, turn_host }, offer_sdp))
}

/// Takes the answer and starts the receive thread.
fn accept(p: Prepared, answer: &str) -> Result<()> {
    let Prepared { mut rtc, socket, mid, pending, local, turn_host } = p;
    for l in answer.lines().filter(|l| l.starts_with("a=candidate")) { log(&format!("remote {l}")); }
    let answer = SdpAnswer::from_sdp_string(answer).map_err(|e| anyhow!("bad answer: {e:?}"))?;
    rtc.sdp_api().accept_answer(pending, answer).map_err(|e| anyhow!("accept answer: {e:?}"))?;
    log(&format!("offer/answer done, media socket {local}"));
    let (tx, rx) = sync_channel::<Au>(8);
    let shared = Arc::new(Shared { frames: Mutex::new(rx), pending: Mutex::new(None), stop: AtomicBool::new(false), want_idr: AtomicBool::new(false),
        state: Mutex::new(State::default()), ctl_out: Mutex::new(Default::default()), move_out: Mutex::new(None), displays: Mutex::new(String::new()),
        shape: Mutex::new((Vec::new(), 0)), unlock: Mutex::new((Vec::new(), 0)) });
    let sh = shared.clone();
    std::thread::Builder::new().name("desk-rx".into()).spawn(move || {
        let r = run(rtc, socket, mid, tx, sh.clone(), turn_host);
        if let Err(e) = &r { log(&format!("session ended: {e:#}")); }
        if let Ok(mut st) = sh.state.lock() { st.closed = true; }
    })?;
    if let Some(old) = SESSION.lock().unwrap().replace(shared) { old.stop.store(true, Ordering::Relaxed); }
    Ok(())
}

fn start(signal: &str, local_ip: &str) -> Result<()> {
    let stun: Vec<String> = STUN.lock().unwrap().split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    let turn = TURN.lock().unwrap().clone();
    let (p, offer_sdp) = prepare(local_ip, stun, turn)?;
    for l in offer_sdp.lines().filter(|l| l.starts_with("a=candidate")) { log(&format!("local {l}")); }
    let answer = post_offer(signal, &offer_sdp)?;
    accept(p, &answer)
}

/// Minimal HTTP/1.1 POST to the PC's signaling server (reached via `adb reverse`, so host is 127.0.0.1).
fn post_offer(host_port: &str, sdp: &str) -> Result<String> {
    let addr: SocketAddr = host_port.parse().context("signaling address")?;
    let mut c = TcpStream::connect_timeout(&addr, Duration::from_secs(3)).context("connect signaling")?;
    c.set_read_timeout(Some(Duration::from_secs(5)))?;
    write!(c, "POST /offer HTTP/1.1\r\nHost: {host_port}\r\nContent-Type: application/sdp\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{sdp}", sdp.len())?;
    let mut r = BufReader::new(c);
    let mut status = String::new();
    r.read_line(&mut status)?;
    if !status.contains(" 200 ") { bail!("signaling: {}", status.trim()); }
    let mut len = None;
    loop {
        let mut h = String::new();
        r.read_line(&mut h)?;
        if h == "\r\n" || h.is_empty() { break; }
        if let Some(v) = h.to_ascii_lowercase().strip_prefix("content-length:") { len = Some(v.trim().parse::<usize>()?); }
    }
    let mut body = vec![0u8; len.unwrap_or(0)];
    r.read_exact(&mut body)?;
    let body = String::from_utf8(body)?;
    if body.starts_with("busy") { bail!("signaling: {body}"); }
    Ok(body)
}

fn run(mut rtc: Rtc, mut socket: netpath::Transport, mid: Mid, tx: SyncSender<Au>, shared: Arc<Shared>, turn_host: Option<String>) -> Result<()> {
    let (mut ctl, mut mv): (Option<str0m::channel::ChannelId>, Option<str0m::channel::ChannelId>) = (None, None);
    let mut buf = vec![0u8; 2000];
    let mut bad_inputs = 0u32;
    // Recovery (Codex R1d-2 review): after a gap, a full queue or a missed decoder input, every following
    // P-frame depends on lost data. Drop AUs until an IDR arrives and keep asking for one (PLI, rate-limited).
    let mut awaiting_idr = true;
    let mut last_pli: Option<Instant> = None;
    let (mut dropped, mut idrs, mut gaps, mut refreshes) = (0u64, 0u64, 0u64, 0u64);
    let conceal = CONCEAL.load(Ordering::Relaxed);
    let mut pli_wanted = false;
    log(&format!("recovery mode: {}", if conceal { "conceal (keep decoding, PLI every 150 ms)" } else { "wait for IDR" }));
    let (mut sent, mut recvd, mut last) = (0u64, 0u64, Instant::now());
    while !shared.stop.load(Ordering::Relaxed) {
        if shared.want_idr.swap(false, Ordering::Relaxed) { if conceal { pli_wanted = true; } else { awaiting_idr = true; } }
        if last.elapsed() >= Duration::from_secs(2) {
            log(&format!("udp sent {sent} recv {recvd} | dropped AUs {dropped} | IDRs {idrs} | gaps {gaps} | refreshes {refreshes} | awaiting IDR {awaiting_idr} in last {:.1}s", last.elapsed().as_secs_f64()));
            dropped = 0; idrs = 0; gaps = 0; refreshes = 0;
            sent = 0; recvd = 0; last = Instant::now();
        }
        let timeout = loop {
            match rtc.poll_output().map_err(|e| anyhow!("{e:?}"))? {
                Output::Timeout(t) => break t,
                Output::Transmit(t) => {
                    sent += 1;
                    if let Err(e) = socket.send(t.source, t.destination, &t.contents) { log(&format!("send {} -> {}: {e}", t.source, t.destination)); }
                }
                Output::Event(e) => match e {
                    Event::IceConnectionStateChange(st) => {
                        log(&format!("ICE {st:?}"));
                        if st == IceConnectionState::Disconnected { return Ok(()); }
                    }
                    Event::Connected => {
                        log("connected (DTLS up)");
                        if let Ok(mut st) = shared.state.lock() { st.connected = true; st.path = socket.path_kind(turn_host.as_deref()); }
                    }
                    Event::ChannelOpen(id, label) => {
                        match label.as_str() { "ctl" => ctl = Some(id), "move" => mv = Some(id), _ => {} }
                        if ctl.is_some() && mv.is_some() { if let Ok(mut st) = shared.state.lock() { st.channels = true; } }
                    }
                    Event::ChannelData(d) if Some(d.id) == ctl => match d.data.first() {
                        // The pointer's shape: width, height, hotspot, RGBA (bounded like the PC's).
                        Some(131) if d.data.len() >= 9 && d.data.len() <= 9 + 128 * 128 * 4 => {
                            let w = u16::from_le_bytes([d.data[1], d.data[2]]) as usize;
                            let h = u16::from_le_bytes([d.data[3], d.data[4]]) as usize;
                            if w > 0 && h > 0 && d.data.len() == 9 + w * h * 4 {
                                if let Ok(mut g) = shared.shape.lock() { g.0 = d.data[1..].to_vec(); g.1 += 1; }
                            }
                        }
                        Some(134) if d.data.len() == 45 => { if let Ok(mut g) = shared.unlock.lock() { g.0 = d.data.to_vec(); g.1 += 1; } }
                        Some(135) if d.data.len() == 2 => { if let Ok(mut g) = shared.unlock.lock() { g.0 = d.data.to_vec(); g.1 += 1; } }
                        Some(133) if d.data.len() == 2 && d.data[1] <= 2 => {
                            if let Ok(mut st) = shared.state.lock() { st.pc_state = d.data[1]; }
                        }
                        Some(132) if d.data.len() == 2 && d.data[1] <= 1 => {
                            if let Ok(mut st) = shared.state.lock() { st.text_focus = (d.data[1] == 1, st.text_focus.1 + 1); }
                        }
                        Some(130) if d.data.len() < 8192 => { if let Ok(mut g) = shared.displays.lock() { *g = String::from_utf8_lossy(&d.data[1..]).into_owned(); } }
                        Some(129) if d.data.len() == 6 => {
                            let x = u16::from_le_bytes([d.data[1], d.data[2]]);
                            let y = u16::from_le_bytes([d.data[3], d.data[4]]);
                            if let Ok(mut st) = shared.state.lock() { st.cursor = (x, y, d.data[5] == 1); }
                        }
                        _ => {}
                    },
                    Event::ChannelClose(id) => {
                        if Some(id) == ctl { ctl = None; }
                        if Some(id) == mv { mv = None; }
                        if let Ok(mut st) = shared.state.lock() { st.channels = false; }
                    }
                    Event::MediaData(d) => {
                        let gap = !d.contiguous;
                        if gap { gaps += 1; if conceal { pli_wanted = true; } else { awaiting_idr = true; } }
                        let idr = has_idr(&d.data);
                        if idr { idrs += 1; pli_wanted = false; }
                        if conceal && has_recovery_point(&d.data) { refreshes += 1; pli_wanted = false; }
                        if !conceal && awaiting_idr && !idr { dropped += 1; continue; }
                        awaiting_idr = false;
                        let au = Au { data: d.data.to_vec(), rtp: d.time.rebase(str0m::media::Frequency::NINETY_KHZ).numer(), mono_ns: mono_ns(), gap };
                        match tx.try_send(au) {
                            Ok(()) => { if let Ok(mut st) = shared.state.lock() { st.frames += 1; } }
                            Err(TrySendError::Full(_)) => { dropped += 1; if conceal { pli_wanted = true; } else { awaiting_idr = true; } } // Java fell behind
                            Err(TrySendError::Disconnected(_)) => return Ok(()),
                        }
                    }
                    _ => {}
                },
            }
        };
        // Queued input for the PC: ordered messages first, then the newest pointer position.
        if let Some(id) = ctl {
            loop {
                let next = shared.ctl_out.lock().ok().and_then(|mut q| q.pop_front());
                let Some(m) = next else { break };
                // Not written (channel busy or closing): keep it first in line and try on the next round.
                let written = rtc.channel(id).is_some_and(|mut ch| ch.write(true, &m).unwrap_or(false));
                if !written {
                    if let Ok(mut q) = shared.ctl_out.lock() { q.push_front(m); }
                    break;
                }
            }
        }
        if let Some(id) = mv {
            if let Some(m) = shared.move_out.lock().ok().and_then(|mut g| g.take()) {
                if let Some(mut ch) = rtc.channel(id) { let _ = ch.write(true, &m); }
            }
        }
        let pli_gap = if conceal { Duration::from_millis(150) } else { Duration::from_millis(300) };
        if (awaiting_idr || pli_wanted) && last_pli.is_none_or(|t| t.elapsed() > pli_gap) {
            if let Some(mut w) = rtc.writer(mid) {
                if w.is_request_keyframe_possible(KeyframeRequestKind::Pli) && w.request_keyframe(None, KeyframeRequestKind::Pli).is_ok() {
                    last_pli = Some(Instant::now());
                }
            }
        }
        // Serve deadlines on time; sub-millisecond waits poll without blocking (see native/desk/src/webrtc.rs).
        let now = Instant::now();
        if timeout <= now {
            rtc.handle_input(Input::Timeout(now)).map_err(|e| anyhow!("{e:?}"))?;
            continue;
        }
        let wait = (timeout - now).min(Duration::from_millis(2));
        let wait = if wait < Duration::from_millis(1) { Duration::ZERO } else { wait };
        let input = match socket.recv(&mut buf, wait) {
            Some((n, source, destination)) => {
                recvd += 1;
                Input::Receive(Instant::now(), Receive {
                    proto: Protocol::Udp, source, destination,
                    contents: buf[..n].try_into().map_err(|e| anyhow!("{e:?}"))?,
                })
            }
            None => { if wait.is_zero() { std::thread::yield_now(); } Input::Timeout(Instant::now()) }
        };
        // A malformed or unexpected datagram must not end the session (R1d-3a: a stray STUN reply did).
        if let Err(e) = rtc.handle_input(input) {
            bad_inputs += 1;
            if bad_inputs <= 5 { log(&format!("ignored input: {e:?}")); }
        }
    }
    Ok(())
}

fn current() -> Option<Arc<Shared>> { SESSION.lock().unwrap().clone() }

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeNext(
    env: JNIEnv, _c: JClass, out: JByteArray, meta: JLongArray,
) -> jint { next(env, out, meta) }

fn next(env: JNIEnv, out: JByteArray, meta: JLongArray) -> jint {
    let Some(s) = current() else { return -1 };
    let taken = s.pending.lock().unwrap().take();
    let au = match taken {
        Some(au) => au,
        None => match s.frames.lock().unwrap().recv_timeout(Duration::from_secs(1)) {
            Ok(au) => au,
            Err(RecvTimeoutError::Timeout) => return 0,
            Err(RecvTimeoutError::Disconnected) => return -1,
        },
    };
    let cap = env.get_array_length(&out).unwrap_or(0) as usize;
    if au.data.len() > cap {
        let need = au.data.len() as jint;
        *s.pending.lock().unwrap() = Some(au); // keep it: Java grows the buffer and calls again
        return -need;
    }
    // SAFETY: u8 and i8 have the same layout.
    let bytes: &[i8] = unsafe { std::slice::from_raw_parts(au.data.as_ptr() as *const i8, au.data.len()) };
    // meta[3..5] (when the array is that long): picture size from an SPS in this AU, else 0.
    let (sw, sh) = sps_size(&au.data).unwrap_or((0, 0));
    let n = env.get_array_length(&meta).unwrap_or(3).min(5) as usize;
    let vals = [au.rtp as i64, au.mono_ns, au.gap as i64, sw as i64, sh as i64];
    if env.set_byte_array_region(&out, 0, bytes).is_err() || env.set_long_array_region(&meta, 0, &vals[..n]).is_err() {
        s.want_idr.store(true, Ordering::Relaxed); // the AU is lost: recover at the next IDR
        return 0;
    }
    au.data.len() as jint
}

/// Java could not feed an AU to the decoder: drop until the next IDR and request one.
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeRequestIdr(_env: JNIEnv, _c: JClass) {
    if let Some(s) = current() { s.want_idr.store(true, Ordering::Relaxed); }
}

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desktest_RtcReceiver_nativeStop(_env: JNIEnv, _c: JClass) { stop() }

fn stop() {
    // Dropping a prepared transport deletes its TURN allocation.
    drop(PREPARED.lock().unwrap().take());
    let taken = SESSION.lock().unwrap().take();
    if let Some(s) = taken { s.stop.store(true, Ordering::Relaxed); }
}

// ---- Pygg Sync app (R1d-3b-2): class vn.inviv.pyggsync.desk.DeskNative ----
// The app keeps every key in Dart: Rust makes the offer, Dart signs it, checks the PC's signed answer
// (binding of both SDPs and identities, docs/remote-desktop/10 §4) and only then hands it here.

fn throw(env: &mut JNIEnv, e: anyhow::Error) { let _ = env.throw_new("java/lang/IllegalStateException", format!("{e:#}")); }

/// turn = "" (none) or "host:port", user, pass on three lines. Returns the handle, a newline, then the offer SDP (null after an exception).
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativePrepare<'a>(
    mut env: JNIEnv<'a>, _c: JClass, turn: JString, relay_only: jni::sys::jboolean,
) -> JString<'a> {
    let res = (|| -> Result<String> {
        let t: String = env.get_string(&turn)?.into();
        let mut parts = t.splitn(3, '\n');
        let turn = match (parts.next(), parts.next(), parts.next()) {
            (Some(s), Some(u), Some(p)) if !s.is_empty() => Some((s.to_string(), u.to_string(), p.to_string(), relay_only != 0)),
            _ => None,
        };
        stop();
        let g = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        CURRENT_GEN.store(g, Ordering::SeqCst);
        let (p, offer) = prepare("auto", vec![], turn)?;
        let mut slot = PREPARED.lock().unwrap();
        // Stopped or replaced while gathering: drop this one (deletes its TURN allocation).
        if CURRENT_GEN.load(Ordering::SeqCst) != g { bail!("cancelled"); }
        *slot = Some((g, p));
        Ok(format!("{g}\n{offer}"))
    })();
    match res.and_then(|o| env.new_string(o).map_err(Into::into)) {
        Ok(s) => s,
        Err(e) => { throw(&mut env, e); JString::default() }
    }
}

/// The answer Dart has checked. 0 ok, -1 error (exception thrown).
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeAccept(mut env: JNIEnv, _c: JClass, handle: jni::sys::jlong, answer: JString) -> jint {
    let res = (|| -> Result<()> {
        let a: String = env.get_string(&answer)?.into();
        // Exactly once, for exactly the offer this handle names.
        let p = {
            let mut slot = PREPARED.lock().unwrap();
            match slot.take() {
                Some((g, p)) if g == handle && CURRENT_GEN.load(Ordering::SeqCst) == handle => p,
                other => { *slot = other; bail!("no prepared offer for this handle"); }
            }
        };
        accept(p, &a)
    })();
    match res { Ok(()) => 0, Err(e) => { throw(&mut env, e); -1 } }
}

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeNext(env: JNIEnv, _c: JClass, out: JByteArray, meta: JLongArray) -> jint { next(env, out, meta) }

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeRequestIdr(_env: JNIEnv, _c: JClass) {
    if let Some(s) = current() { s.want_idr.store(true, Ordering::Relaxed); }
}

#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeStop(_env: JNIEnv, _c: JClass, handle: jni::sys::jlong) {
    // Only the current handle (or 0: everything) may stop; an old one is ignored.
    if handle == 0 || CURRENT_GEN.load(Ordering::SeqCst) == handle { CURRENT_GEN.store(0, Ordering::SeqCst); stop(); }
}

/// "connected,closed,path,frames,cursorX,cursorY,cursorVisible,channels,shapeSeq,textFocus,focusSeq,pcState" for the app ("" without a session).
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeState<'a>(env: JNIEnv<'a>, _c: JClass) -> JString<'a> {
    let text = current().and_then(|s| {
        let shape = s.shape.lock().map(|g| g.1).unwrap_or(0);
        s.state.lock().ok().map(|st| format!("{},{},{},{},{},{},{},{},{},{},{},{}", st.connected as u8, st.closed as u8,
            if st.path.is_empty() { "unknown" } else { st.path }, st.frames, st.cursor.0, st.cursor.1, st.cursor.2 as u8, st.channels as u8, shape,
            st.text_focus.0 as u8, st.text_focus.1, st.pc_state))
    }).unwrap_or_default();
    env.new_string(text).unwrap_or_default()
}

/// The PC's display list (JSON, message 130), "" until it arrives.
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeDisplays<'a>(env: JNIEnv<'a>, _c: JClass) -> JString<'a> {
    let text = current().and_then(|s| s.displays.lock().ok().map(|g| g.clone())).unwrap_or_default();
    env.new_string(text).unwrap_or_default()
}

/// Queues one message for the PC: channel 0 = `ctl` (in order), 1 = `move` (only the newest is kept).
/// The PC validates every message and decides from the grant what it may do. 0 queued, -1 refused.
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeSend(env: JNIEnv, _c: JClass, channel: jint, data: JByteArray) -> jint {
    let Some(s) = current() else { return -1 };
    let Ok(bytes) = env.convert_byte_array(&data) else { return -1 };
    if bytes.is_empty() || bytes.len() > 300 { return -1; }
    match channel {
        0 => {
            let Ok(mut q) = s.ctl_out.lock() else { return -1 };
            // Bounded, and a release is never dropped (Codex round 12, item 2): when the PC cannot keep
            // up, everything waiting is dropped and replaced by one release-all, so nothing stays held.
            // -2 tells the app to forget what it thinks is held.
            if q.len() >= CTL_QUEUE {
                q.clear();
                q.push_back(vec![6]);
                return -2;
            }
            q.push_back(bytes);
            0
        }
        1 => { if let Ok(mut g) = s.move_out.lock() { *g = Some(bytes); } 0 }
        _ => -1,
    }
}

/// The pointer's shape: width u16, height u16, hot_x u16, hot_y u16 (little-endian), then RGBA.
/// Empty until one arrived.
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeCursorShape<'a>(env: JNIEnv<'a>, _c: JClass) -> JByteArray<'a> {
    let bytes = current().and_then(|s| s.shape.lock().ok().map(|g| g.0.clone())).unwrap_or_default();
    env.byte_array_from_slice(&bytes).unwrap_or_default()
}

/// Unlocking: sequence u64 LE, then the newest 134 or 135 message. Empty until one arrived.
#[no_mangle]
pub extern "system" fn Java_vn_inviv_pyggsync_desk_DeskNative_nativeUnlock<'a>(env: JNIEnv<'a>, _c: JClass) -> JByteArray<'a> {
    let bytes = current().and_then(|s| s.unlock.lock().ok().and_then(|g| (g.1 > 0).then(|| [&g.1.to_le_bytes()[..], &g.0[..]].concat()))).unwrap_or_default();
    env.byte_array_from_slice(&bytes).unwrap_or_default()
}
