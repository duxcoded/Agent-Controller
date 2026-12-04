//! R1d-1: WebRTC host with str0m (sans-IO). Sends the NVENC H.264 stream to a standard
//! browser viewer (Chrome on the phone), so we can measure the "libwebrtc receiver" path.
//!
//! Signaling: a tiny HTTP server on 127.0.0.1 (reached from the phone via `adb reverse`):
//!   GET /        -> viewer page
//!   POST /offer  -> body: SDP offer text, reply: SDP answer text
//! Media: UDP over the LAN with a host candidate on `host_ip` (ICE, DTLS-SRTP, TWCC/BWE by str0m).
//! Spike only: one viewer, no auth. Never bind the HTTP server to a non-loopback address.

use anyhow::{anyhow, Context, Result};
#[cfg(feature = "bench")]
use std::io::{BufRead, BufReader, Read, Write};
#[cfg(feature = "bench")]
use std::net::{TcpListener, TcpStream};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use str0m::bwe::{Bitrate, BweKind};
use str0m::change::SdpOffer;
use str0m::format::Codec;
use str0m::media::{MediaKind, MediaTime, Mid};
use str0m::net::{Protocol, Receive};
/// Split on LF: each SDP line keeps its trailing CR, and joining with LF restores CRLF.
#[cfg(feature = "bench")]
const CRLF: &str = "\n";
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};

/// One encoded access unit (Annex-B) and when its desktop frame was presented.
pub struct Frame {
    pub data: Vec<u8>,
    pub captured: Instant,
}

/// Shared with the capture/encode loop.
pub struct Handle {
    /// Sender of the current session; a new offer replaces it, which ends the old session's loop.
    pub tx: Arc<Mutex<Option<SyncSender<Frame>>>>,
    /// Set when the viewer connects or asks for a keyframe (PLI/FIR): encode the next frame as IDR.
    pub want_idr: Arc<AtomicBool>,
    /// True once ICE is connected and the video m-line is known.
    pub ready: Arc<AtomicBool>,
    /// Encoder target from the bandwidth estimate (0 = keep the configured bitrate).
    pub target_bps: Arc<std::sync::atomic::AtomicU64>,
    /// Set when a (new) viewer connects: the next frame must be a real IDR with SPS/PPS, never an intra refresh
    /// (Codex R1d-2d review: a decoder starts at an IDR).
    pub need_idr: Arc<AtomicBool>,
    /// Age in ms of the frame str0m's pacer is sending now (0 when everything written is sent): the send backlog
    /// the capture loop uses to skip frames before encoding (Codex R1d-2d review).
    pub backlog_ms: Arc<std::sync::atomic::AtomicU64>,
}

/// The atomics a session shares with the capture loop.
#[derive(Clone)]
struct Ctl {
    want_idr: Arc<AtomicBool>,
    need_idr: Arc<AtomicBool>,
    ready: Arc<AtomicBool>,
    target_bps: Arc<std::sync::atomic::AtomicU64>,
    backlog_ms: Arc<std::sync::atomic::AtomicU64>,
}

impl Handle {
    /// Queues an encoded frame for the current session. False if there is no session or its queue is full.
    pub fn send(&self, f: Frame) -> bool {
        match self.tx.lock().unwrap().as_ref() { Some(t) => t.try_send(f).is_ok(), None => false }
    }
}

impl Handle {
    fn new() -> Handle {
        str0m::crypto::from_feature_flags().install_process_default();
        Handle { tx: Arc::new(Mutex::new(None)), want_idr: Arc::new(AtomicBool::new(false)), ready: Arc::new(AtomicBool::new(false)),
            target_bps: Arc::new(std::sync::atomic::AtomicU64::new(0)), need_idr: Arc::new(AtomicBool::new(false)),
            backlog_ms: Arc::new(std::sync::atomic::AtomicU64::new(0)) }
    }
    fn ctl(&self) -> Ctl {
        Ctl { want_idr: self.want_idr.clone(), need_idr: self.need_idr.clone(), ready: self.ready.clone(), target_bps: self.target_bps.clone(), backlog_ms: self.backlog_ms.clone() }
    }
    /// `--agent-ipc` (docs/remote-desktop/10 §7): no HTTP server; the agent hands over the one offer.
    pub fn for_agent() -> Handle { Handle::new() }
    /// Starts the session for `offer` (media sockets on every usable interface when `host_ip` is unspecified).
    pub fn accept(&self, offer: &str, host_ip: IpAddr, start_bitrate_mbps: u64, turn: Option<Turn>, prepared: Option<Prepared>) -> Result<String> {
        accept(offer, &self.tx, host_ip, start_bitrate_mbps, &self.ctl(), turn, prepared)
    }
}

/// Spike signaling over HTTP on loopback (`adb reverse`). Not in the helper build.
#[cfg(feature = "bench")]
pub fn start(http_port: u16, host_ip: IpAddr, start_bitrate_mbps: u64, peer_ip: Option<IpAddr>) -> Result<Handle> {
    let h = Handle::new();
    let slot = h.tx.clone();
    let listener = TcpListener::bind(("127.0.0.1", http_port)).context("bind signaling port")?;
    println!("webrtc: viewer at http://localhost:{http_port}/ (phone: adb reverse tcp:{http_port} tcp:{http_port}); media on {host_ip}");
    let ctl = h.ctl();
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            if let Err(e) = handle_http(conn, &slot, host_ip, start_bitrate_mbps, peer_ip, &ctl) {
                eprintln!("webrtc http: {e:#}");
            }
        }
    });
    Ok(h)
}

#[cfg(feature = "bench")]
fn handle_http(mut c: TcpStream, slot: &Arc<Mutex<Option<SyncSender<Frame>>>>, host_ip: IpAddr, mbps: u64, peer_ip: Option<IpAddr>,
    ctl: &Ctl) -> Result<()> {
    let mut r = BufReader::new(c.try_clone()?);
    let mut line = String::new();
    r.read_line(&mut line)?;
    let mut len = 0usize;
    loop {
        let mut h = String::new();
        r.read_line(&mut h)?;
        if h == "\r\n" || h.is_empty() { break; }
        if let Some(v) = h.to_ascii_lowercase().strip_prefix("content-length:") { len = v.trim().parse()?; }
    }
    if line.starts_with("GET") {
        return reply(&mut c, "text/html; charset=utf-8", include_str!("viewer.html").as_bytes());
    }
    if !line.starts_with("POST /offer") { return reply(&mut c, "text/plain", b"not found"); }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body)?;
    let mut sdp = String::from_utf8(body)?;
    // Spike only: Chrome hides LAN IPs behind mDNS names (xxxx.local) that str0m cannot resolve.
    // Replace them with the phone's known address. The product uses STUN/TURN instead (R1d-3).
    if let Some(ip) = peer_ip {
        sdp = sdp.split(CRLF).map(|l| {
            if l.starts_with("a=candidate") {
                l.split(' ').map(|w| if w.ends_with(".local") { ip.to_string() } else { w.to_string() }).collect::<Vec<_>>().join(" ")
            } else { l.to_string() }
        }).collect::<Vec<_>>().join(CRLF);
    }
    let turn = match (std::env::var("DESK_TURN"), std::env::var("DESK_TURN_USER"), std::env::var("DESK_TURN_PASS")) {
        (Ok(server), Ok(user), Ok(pass)) => Some(Turn { server, user, pass }),
        _ => None,
    };
    let answer = accept(&sdp, slot, host_ip, mbps, ctl, turn, None)?;
    reply(&mut c, "application/sdp", answer.as_bytes())
}

/// TURN server (host:port) and short-lived credentials; never logged.
pub struct Turn { pub server: String, pub user: String, pub pass: String }

/// Set to end the session cleanly: the session thread returns, which drops the transport and so
/// deletes its TURN allocation (an allocation left behind holds coturn's per-identity quota).
pub static STOP: AtomicBool = AtomicBool::new(false);

/// Setup timings of the last accepted offer (for the agent's answer).
pub static TIMING: Mutex<Vec<(&'static str, u128)>> = Mutex::new(Vec::new());

/// Displays the phone can pick (JSON, message 130), set by the capture loop.
pub static DISPLAYS: Mutex<String> = Mutex::new(String::new());
/// Bumped when DISPLAYS changes, so the session thread sends it again.
pub static DISPLAYS_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
/// The display the phone asked for (-1: none pending), read by the capture loop.
pub static DISPLAY_REQUEST: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);
/// Pointer on the shown display: (x, y in 0..65535, visible, sequence), set by the capture loop.
pub static CURSOR: Mutex<(u16, u16, bool, u64)> = Mutex::new((0, 0, false, 0));
/// The pointer's shape (message 131) and a sequence number, set by the capture loop.
pub static CURSOR_SHAPE: Mutex<(Option<crate::cursor::Shape>, u64)> = Mutex::new((None, 0));

/// Data channel messages from the phone (docs/remote-desktop/14): only the `ctl` and `move` labels
/// count; `move` carries pointer moves only. Display choice works in every session, input only with
/// control. Too many malformed messages close the channel.
fn on_channel_data(label: Option<&str>, data: &[u8], bad: &mut u32) {
    let Some(label) = label else { return };
    // Unlocking (docs/remote-desktop/17): the request and signature, and input for the lock screen.
    if label == "ctl" && crate::unlock::on_ctl(data) { return; }
    if matches!(crate::input::parse(data), Some(m) if !matches!(m, crate::input::Msg::Display(_))) && crate::unlock::forward(data) { return; }
    match crate::input::parse(data) {
        Some(crate::input::Msg::Display(i)) if label == "ctl" => DISPLAY_REQUEST.store(i as i32, Ordering::Relaxed),
        Some(m @ crate::input::Msg::Move { .. }) => { crate::input::apply(&m); }
        Some(m) if label == "ctl" => { crate::input::apply(&m); }
        _ => { *bad += 1; if *bad <= 3 { println!("webrtc: malformed message on {label}: {} bytes, type {:?}", data.len(), data.first()); } }
    }
}

/// Session events for the agent (`--agent-ipc`): one JSON object per line.
pub static EVENTS: std::sync::OnceLock<SyncSender<String>> = std::sync::OnceLock::new();
fn event(v: String) { if let Some(t) = EVENTS.get() { let _ = t.try_send(v); } }

/// Takes one SDP offer, starts its session thread, returns the SDP answer.
/// Media sockets with their candidates, gathered before the offer arrives (a warm helper,
/// R1d-3b setup time) or right after it.
pub struct Prepared { transport: netpath::Transport, cands: netpath::Candidates, relayed: Option<(SocketAddr, SocketAddr)>, gather_ms: u128, turn_host: Option<String> }
impl Prepared {
    /// Keeps the TURN allocation refreshed while waiting for an offer; drops anything received.
    pub fn idle(&mut self, wait: Duration) { let mut buf = [0u8; 1500]; let _ = self.transport.recv(&mut buf, wait); }
    pub fn gather_ms(&self) -> u128 { self.gather_ms }
    pub fn has_relay(&self) -> bool { self.relayed.is_some() }
}
/// One socket per usable interface (or only `host_ip`), server-reflexive candidates and a TURN relay,
/// STUN and TURN at the same time.
pub fn prepare(host_ip: IpAddr, turn: Option<&Turn>) -> Result<Prepared> {
    let filter = if host_ip.is_unspecified() { netpath::Filter::default() } else { netpath::Filter { only: vec![host_ip], ..Default::default() } };
    let mut transport = netpath::Transport::bind(&filter).context("bind media UDP")?;
    let mut stun: Vec<String> = std::env::var("DESK_STUN").ok().map(|v| v.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()).unwrap_or_default();
    // The TURN server also answers STUN: our public address lets a peer that only offers a relay
    // candidate add a TURN permission for this PC's IP (both NATs are symmetric, R1d-3a).
    if stun.is_empty() { if let Some(t) = turn { stun.push(t.server.clone()); } }
    let t_gather = Instant::now();
    let wait = Duration::from_millis(if turn.is_some() { 3000 } else if stun.is_empty() { 0 } else { 500 });
    let (cands, relayed) = transport.gather_with_turn(&stun, turn.map(|t| (t.server.as_str(), t.user.as_str(), t.pass.as_str())), wait);
    let gather_ms = t_gather.elapsed().as_millis();
    match relayed {
        Some((r, base)) => println!("webrtc: relay candidate {r} (base {base}, {gather_ms} ms)"),
        None if turn.is_some() => println!("webrtc: TURN allocation failed"),
        None => {}
    }
    let turn_host = turn.and_then(|t| t.server.rsplit_once(':').map(|(h, _)| h.trim_matches(['[', ']']).to_string()));
    Ok(Prepared { transport, cands, relayed, gather_ms, turn_host })
}

/// Takes one SDP offer, starts its session thread, returns the SDP answer.
fn accept(sdp: &str, slot: &Arc<Mutex<Option<SyncSender<Frame>>>>, host_ip: IpAddr, mbps: u64, ctl: &Ctl, turn: Option<Turn>, prepared: Option<Prepared>) -> Result<String> {
    let offer = SdpOffer::from_sdp_string(&sdp).map_err(|e| anyhow!("bad offer: {e:?}"))?;
    // A new viewer replaces the current one (reconnects, app restarts): dropping the old sender ends its loop.
    let (ftx, frames) = sync_channel::<Frame>(8);
    ctl.ready.store(false, Ordering::Relaxed);
    ctl.target_bps.store(0, Ordering::Relaxed);
    ctl.backlog_ms.store(0, Ordering::Relaxed);
    if slot.lock().unwrap().replace(ftx).is_some() { println!("webrtc: new viewer replaces the previous session"); }

    let mut cfg = RtcConfig::new().clear_codecs().enable_h264(true);
    // DESK_NO_BWE=1: no bandwidth estimation, so str0m's pacer sends immediately (diagnostic).
    if std::env::var_os("DESK_NO_BWE").is_none() { cfg = cfg.enable_bwe(Some(Bitrate::mbps(mbps))); }
    // The binding signature relies on str0m refusing a DTLS certificate that does not match the
    // signed SDP (docs/remote-desktop/10): never turn that off.
    assert!(cfg.fingerprint_verification(), "DTLS fingerprint verification must stay on");
    let mut rtc = cfg.build(Instant::now());
    // DESK_RELAY_ONLY=1 offers only the relayed candidate, to force the TURN path in measurements.
    let relay_only = std::env::var_os("DESK_RELAY_ONLY").is_some();
    let warm = prepared.is_some();
    let Prepared { transport, cands, relayed, gather_ms, turn_host } = match prepared { Some(p) => p, None => prepare(host_ip, turn.as_ref())? };
    if let Some((r, base)) = relayed { if let Ok(c) = Candidate::relayed(r, base, "udp") { rtc.add_local_candidate(c); } }
    if let Ok(mut t) = TIMING.lock() { *t = vec![("gatherMs", if warm { 0 } else { gather_ms }), ("srflx", cands.srflx.len() as u128), ("relay", relayed.is_some() as u128), ("warm", warm as u128)]; }
    for (name, a) in cands.host.iter().filter(|_| !relay_only) {
        match Candidate::host(*a, "udp") {
            Ok(c) => { rtc.add_local_candidate(c); println!("webrtc: host candidate {a} ({name})"); }
            Err(e) => println!("webrtc: skip host {a}: {e:?}"),
        }
    }
    for (m, base, server) in cands.srflx.iter().filter(|_| !relay_only) {
        if let Ok(c) = Candidate::server_reflexive(*m, *base, "udp") { rtc.add_local_candidate(c); println!("webrtc: srflx candidate {m} (base {base}, via {server})"); }
    }
    let answer = rtc.sdp_api().accept_offer(offer).map_err(|e| anyhow!("accept offer: {e:?}"))?;
    println!("webrtc: offer accepted, {} media socket(s)", cands.host.len());
    let ctl = ctl.clone();
    std::thread::spawn(move || {
        let r = run(rtc, transport, frames, ctl, turn_host);
        if let Err(e) = &r { eprintln!("webrtc: session ended: {e:#}"); }
        event(format!("{{\"state\":\"closed\",\"reason\":\"{}\"}}", if r.is_ok() { "ended" } else { "error" }));
    });
    Ok(answer.to_sdp_string())
}

#[cfg(feature = "bench")]
fn reply(c: &mut TcpStream, ctype: &str, body: &[u8]) -> Result<()> {
    write!(c, "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", body.len())?;
    c.write_all(body)?;
    Ok(())
}

fn run(mut rtc: Rtc, mut net: netpath::Transport, frames: Receiver<Frame>, ctl: Ctl, turn_host: Option<String>) -> Result<()> {
    let Ctl { want_idr, need_idr, ready, target_bps, backlog_ms } = ctl;
    // Send backlog from the clear RTP header of outgoing media packets (SRTP leaves it unencrypted): the media
    // RTP timestamp minus a fixed offset is the 90 kHz time we wrote, so its age is how far behind the pacer is.
    let mut first_written: Option<u32> = None;
    let mut last_written: u32 = 0;
    let mut rtp_offset: Option<u32> = None;
    let mut last_sent: Option<u32> = None;
    let mut max_backlog = 0u64;
    // Encoder target = 80% of the estimate (headroom for RTP/SRTP, RTCP, RTX), within 1..DESK_MAX_MBPS (default 20) Mbit/s:
    // fall at once when the estimate drops, rise at most every second (Codex R1d-2 review).
    let mut last_raise = Instant::now();
    // Share of the estimate the encoder may use (DESK_BWE_SHARE, default 0.6; R1d-2f: 0.8 overran a 6 Mbit/s cap): the rest is for RTP/SRTP, RTCP, RTX and probes.
    let bwe_share: f64 = std::env::var("DESK_BWE_SHARE").ok().and_then(|v| v.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v > 0.0 && *v <= 1.0).unwrap_or(0.6);
    let drop_pct: u64 = std::env::var("DESK_DROP_PCT").ok().and_then(|v| v.parse().ok()).unwrap_or(0);
    let mut rng: u64 = 0x2545_f491_4f6c_dd1d;
    let mut emu = NetEmu::from_env();
    let epoch = Instant::now();
    let mut mid: Option<Mid> = None;
    let mut pt = None;
    let mut connected = false;
    let mut buf = vec![0u8; 2000];
    let mut bad_inputs = 0u32;
    // Data channels (docs/remote-desktop/14): the two labels the phone opens, nothing else.
    let mut channels: std::collections::HashMap<str0m::channel::ChannelId, &'static str> = Default::default();
    let mut bad_messages = 0u32;
    let (mut sent_displays, mut sent_cursor, mut last_cursor) = (0u64, 0u64, Instant::now());
    let mut sent_shape = 0u64;
    // Text focus (message 132): only results from checks made in this session.
    let mut sent_focus = crate::focus::TEXT_FOCUS.lock().unwrap().1;
    // Locked PC or administrator prompt (message 133): checked twice a second, sent when it changes
    // and once when the channel opens (sent_lock starts unknown).
    let (mut sent_lock, mut lock_state, mut lock_checked) = (u8::MAX, crate::lockstate::USABLE, Instant::now() - Duration::from_secs(1));
    // Whatever happens below, this session lifts every key and button it pressed.
    struct Lift;
    impl Drop for Lift { fn drop(&mut self) { crate::input::release_all(); } }
    let _lift = Lift;
    let mut last_bwe = Instant::now();
    let mut stats = Stats::default();
    loop {
        if STOP.load(Ordering::Relaxed) { return Ok(()); }
        // PC -> phone on `ctl`: the display list when it changes, the pointer at most 30 times a second.
        if let Some(ctl) = channels.iter().find(|(_, l)| **l == "ctl").map(|(id, _)| *id) {
            let seq = DISPLAYS_SEQ.load(Ordering::Relaxed);
            if seq != sent_displays {
                let json = DISPLAYS.lock().unwrap().clone();
                if let Some(mut ch) = rtc.channel(ctl) { if ch.write(true, &[&[130u8][..], json.as_bytes()].concat()).is_ok() { sent_displays = seq; } }
            }
            // The pointer's shape when it changes (also once the channel opens: sent_shape starts at 0).
            let (shape, seq) = { let g = CURSOR_SHAPE.lock().unwrap(); (g.0.clone(), g.1) };
            if seq != sent_shape {
                if let Some(s) = shape {
                    if let Some(mut ch) = rtc.channel(ctl) { if ch.write(true, &s.message()).is_ok() { sent_shape = seq; } }
                } else { sent_shape = seq; }
            }
            if lock_checked.elapsed() >= Duration::from_millis(500) {
                lock_checked = Instant::now();
                let now = crate::lockstate::current();
                if now != lock_state { println!("webrtc: PC state {lock_state} -> {now} (0 usable, 1 locked, 2 secure prompt)"); }
                lock_state = now;
            }
            if lock_state != sent_lock {
                if let Some(mut ch) = rtc.channel(ctl) { if ch.write(true, &[133, lock_state]).is_ok() { sent_lock = lock_state; } }
            }
            // Unlock challenge and result (134, 135).
            loop {
                let Some(m) = crate::unlock::OUT.lock().unwrap().pop_front() else { break };
                if let Some(mut ch) = rtc.channel(ctl) { let _ = ch.write(true, &m); }
            }
            let (text, seq) = *crate::focus::TEXT_FOCUS.lock().unwrap();
            if seq != sent_focus {
                if let Some(mut ch) = rtc.channel(ctl) { if ch.write(true, &[132, text as u8]).is_ok() { sent_focus = seq; } }
            }
            let c = *CURSOR.lock().unwrap();
            if c.3 != sent_cursor && last_cursor.elapsed() >= Duration::from_millis(33) {
                let mut m = vec![129u8];
                m.extend_from_slice(&c.0.to_le_bytes()); m.extend_from_slice(&c.1.to_le_bytes()); m.push(c.2 as u8);
                if let Some(mut ch) = rtc.channel(ctl) { if ch.write(true, &m).is_ok() { sent_cursor = c.3; last_cursor = Instant::now(); } }
            }
        }
        // Write every encoded frame in order (H.264 P-frames depend on earlier ones: never drop after encode).
        loop {
            match frames.try_recv() {
                Ok(f) => {
                    if let (true, Some(m), Some(p)) = (connected, mid, pt) {
                        if let Some(w) = rtc.writer(m) {
                            let ts = MediaTime::from_90khz((f.captured.saturating_duration_since(epoch).as_micros() * 9 / 100) as u64);
                            let t90 = ts.numer() as u32;
                            first_written.get_or_insert(t90);
                            last_written = t90;
                            w.write(p, f.captured, ts, f.data).map_err(|e| anyhow!("write: {e:?}"))?;
                        }
                    }
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => return Ok(()),
            }
        }
        let timeout = loop {
            match rtc.poll_output().map_err(|e| anyhow!("poll: {e:?}"))? {
                Output::Timeout(t) => break t,
                Output::Transmit(t) => {
                    stats.tx_pkts += 1; stats.tx_bytes += t.contents.len() as u64;
                    let c = &t.contents;
                    if let (Some(p), Some(first)) = (pt, first_written) {
                        if c.len() >= 12 && c[0] >> 6 == 2 && c[1] & 0x7f == *p as u8 {
                            let rtp = u32::from_be_bytes([c[4], c[5], c[6], c[7]]);
                            let off = *rtp_offset.get_or_insert(rtp.wrapping_sub(first));
                            last_sent = Some(rtp.wrapping_sub(off));
                        }
                    }
                    // Test only: DESK_DROP_PCT=1 drops ~1% of outgoing datagrams to exercise loss recovery.
                    if drop_pct > 0 { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; if rng % 1000 < drop_pct * 10 { stats.dropped += 1; continue; } }
                    if let Some(em) = emu.as_mut() { em.push(Instant::now(), t.source, t.destination, t.contents.to_vec(), &mut stats); continue; }
                    if let Err(e) = net.send(t.source, t.destination, &t.contents) { stats.send_errs += 1; if stats.send_errs < 5 { eprintln!("webrtc: send_to: {e}"); } }
                }
                Output::Event(e) => match e {
                    Event::IceConnectionStateChange(s) => {
                        println!("webrtc: ICE {s:?}");
                        if s == IceConnectionState::Disconnected { return Ok(()); }
                    }
                    Event::Connected => {
                        connected = true;
                        event(format!("{{\"state\":\"connected\",\"path\":\"{}\"}}", net.path_kind(turn_host.as_deref())));
                        need_idr.store(true, Ordering::Relaxed);
                        // Probe toward the top quality even while the encoder sends less (a low ladder level, R1d-2f):
                        // without a desired rate the estimate is application-limited and never climbs back.
                        let max = std::env::var("DESK_MAX_MBPS").ok().and_then(|v| v.parse::<f64>().ok()).unwrap_or(20.0);
                        rtc.bwe().set_bitrate(Bitrate::kbps(0), Bitrate::kbps((max / bwe_share * 1000.0) as u64));
                    }
                    Event::MediaAdded(m) if m.kind == MediaKind::Video => {
                        mid = Some(m.mid);
                        if let Some(w) = rtc.writer(m.mid) {
                            // Prefer a payload whose profile matches what NVENC sends (High = 0x64, else Constrained Baseline).
                            let want = if std::env::var("DESK_PROFILE").as_deref() == Ok("baseline") { 0x42 } else { 0x64 };
                            let h264: Vec<_> = w.payload_params().filter(|p| p.spec().codec == Codec::H264).collect();
                            let pick = h264.iter().find(|p| p.spec().format.profile_level_id.is_some_and(|id| id >> 16 == want)).or(h264.first());
                            pt = pick.map(|p| p.pt());
                            println!("webrtc: video mid {:?}, H.264 pt {:?} profile-level-id {:x?} (offered: {:x?})", m.mid, pt,
                                pick.and_then(|p| p.spec().format.profile_level_id),
                                h264.iter().map(|p| p.spec().format.profile_level_id).collect::<Vec<_>>());
                        }
                    }
                    Event::KeyframeRequest(_) => want_idr.store(true, Ordering::Relaxed),
                    Event::ChannelOpen(id, label) => {
                        let known = match label.as_str() { "ctl" => Some("ctl"), "move" => Some("move"), _ => None };
                        // At most one channel per label; anything else is closed.
                        match known.filter(|l| !channels.values().any(|v| v == l)) {
                            Some(l) => { channels.insert(id, l); println!("webrtc: channel {l} open"); }
                            None => rtc.direct_api().close_data_channel(id),
                        }
                    }
                    Event::ChannelData(d) => {
                        on_channel_data(channels.get(&d.id).copied(), &d.data, &mut bad_messages);
                        if bad_messages > 64 {
                            println!("webrtc: too many malformed messages, closing the channels");
                            crate::input::release_all();
                            for id in channels.drain().map(|(id, _)| id).collect::<Vec<_>>() { rtc.direct_api().close_data_channel(id); }
                        }
                    }
                    Event::ChannelClose(id) => { if channels.remove(&id).is_some() { crate::input::release_all(); } }
                    Event::EgressBitrateEstimate(BweKind::Twcc { estimate: b, .. }) | Event::EgressBitrateEstimate(BweKind::Remb { estimate: b, .. }) => {
                        stats.bwe_events += 1;
                        stats.last_estimate = b.as_u64();
                        if std::env::var_os("DESK_FIXED_BITRATE").is_none() {
                            let max = std::env::var("DESK_MAX_MBPS").ok().and_then(|v| v.parse::<u64>().ok()).unwrap_or(20) * 1_000_000;
                            let want = ((b.as_u64() as f64 * bwe_share) as u64).clamp(1_000_000, max);
                            let cur = target_bps.load(Ordering::Relaxed);
                            if cur == 0 || want < cur || last_raise.elapsed() > Duration::from_secs(1) {
                                if want > cur { last_raise = Instant::now(); }
                                target_bps.store(want, Ordering::Relaxed);
                            }
                        }
                    }
                    other => { stats.other_events += 1; if stats.other_events < 20 { println!("webrtc: event {:?}", std::mem::discriminant(&other)); } }
                },
            }
        };
        ready.store(connected && pt.is_some(), Ordering::Relaxed);
        let backlog = match last_sent {
            Some(s) if s != last_written => {
                let now90 = (Instant::now().saturating_duration_since(epoch).as_micros() * 9 / 100) as u32;
                (now90.wrapping_sub(s) / 90) as u64
            }
            _ => 0,
        }.min(10_000);
        backlog_ms.store(backlog, Ordering::Relaxed);
        max_backlog = max_backlog.max(backlog);
        if last_bwe.elapsed() >= Duration::from_secs(2) {
            let secs = last_bwe.elapsed().as_secs_f64();
            println!("webrtc: {:.0} pkt/s {:.2} Mbit/s sent | bwe events {} last estimate {:.2} Mbit/s | late pacer deadlines {} | send errors {} | test-dropped {} | emu dropped {} queue {:.0} ms | max send backlog {} ms",
                stats.tx_pkts as f64 / secs, stats.tx_bytes as f64 * 8.0 / secs / 1e6, stats.bwe_events, stats.last_estimate as f64 / 1e6, stats.late, stats.send_errs, stats.dropped, stats.emu_dropped, emu.as_ref().map_or(0.0, |e| e.queue_ms(Instant::now())), max_backlog);
            max_backlog = 0;
            stats.tx_pkts = 0; stats.tx_bytes = 0; stats.late = 0;
            last_bwe = Instant::now();
        }
        // Serve the pacer on time (Codex R1d review): str0m's leaky-bucket pacer releases one packet per
        // handle_timeout, so a deadline that has passed must be handled now, not after a socket wait,
        // and sub-millisecond waits must not go through SO_RCVTIMEO (coarse on Windows).
        let now = Instant::now();
        let timeout = match emu.as_mut() {
            Some(em) => { em.flush(now, &mut net); em.next().map_or(timeout, |t| t.min(timeout)) }
            None => timeout,
        };
        if timeout <= now {
            if now.duration_since(timeout) > Duration::from_millis(2) { stats.late += 1; }
            rtc.handle_input(Input::Timeout(now)).map_err(|e| anyhow!("timeout: {e:?}"))?;
            continue;
        }
        // Waits on all media sockets (netpath polls them together); sub-millisecond waits only drain.
        let wait = (timeout - now).min(Duration::from_millis(2));
        let wait = if wait < Duration::from_millis(1) { Duration::ZERO } else { wait };
        let input = match net.recv(&mut buf, wait) {
            Some((n, source, destination)) => Input::Receive(Instant::now(), Receive {
                proto: Protocol::Udp, source, destination,
                contents: buf[..n].try_into().map_err(|e| anyhow!("{e:?}"))?,
            }),
            None => { if wait.is_zero() { std::thread::yield_now(); } Input::Timeout(Instant::now()) }
        };
        // A malformed or unexpected datagram must not end the session (R1d-3a: a stray STUN reply did).
        if let Err(e) = rtc.handle_input(input) {
            bad_inputs += 1;
            if bad_inputs <= 5 { eprintln!("webrtc: ignored input: {e:?}"); }
        }
    }
}

#[derive(Default)]
struct Stats { emu_dropped: u64, dropped: u64, tx_pkts: u64, tx_bytes: u64, bwe_events: u64, last_estimate: u64, late: u64, send_errs: u64, other_events: u64 }

/// Test-only network emulation on the PC->viewer media path (R1d, before Internet tests):
///   DESK_DELAY_MS   extra one-way delay
///   DESK_JITTER_MS  uniform extra delay 0..J per packet (can reorder)
///   DESK_BURST      "P,L": with probability P% a packet starts a burst that drops L packets
///   DESK_CAP_MBPS   bottleneck rate; packets queue behind it, drop-tail beyond 200 ms of queue
///   DESK_CAP_SCHEDULE  "M:S,M:S,..." the cap changes over time (M Mbit/s for S seconds, 0 = no cap), repeating
/// Return traffic (RTCP feedback) is not affected.
struct NetEmu {
    delay: Duration,
    jitter_ms: u64,
    burst_pct: f64,
    burst_len: u64,
    cap_bps: f64,
    /// (cap bit/s, seconds) steps of DESK_CAP_SCHEDULE and when the schedule started.
    schedule: Vec<(f64, f64)>,
    started: Instant,
    burst_left: u64,
    link_free: Instant,
    rng: u64,
    heap: std::collections::BinaryHeap<std::cmp::Reverse<(Instant, u64, SocketAddr, SocketAddr, Vec<u8>)>>,
    seq: u64,
}

impl NetEmu {
    fn from_env() -> Option<Self> {
        let num = |k: &str| std::env::var(k).ok().and_then(|v| v.parse::<f64>().ok());
        let delay = num("DESK_DELAY_MS").unwrap_or(0.0);
        let jitter = num("DESK_JITTER_MS").unwrap_or(0.0);
        let cap = num("DESK_CAP_MBPS").unwrap_or(0.0);
        let (bp, bl) = std::env::var("DESK_BURST").ok().and_then(|v| {
            let (a, b) = v.split_once(',')?;
            Some((a.trim().parse::<f64>().ok()?, b.trim().parse::<u64>().ok()?))
        }).unwrap_or((0.0, 0));
        let schedule: Vec<(f64, f64)> = std::env::var("DESK_CAP_SCHEDULE").ok().map(|v| v.split(',').filter_map(|step| {
            let (m, sec) = step.split_once(':')?;
            Some((m.trim().parse::<f64>().ok()? * 1e6, sec.trim().parse::<f64>().ok()?))
        }).collect()).unwrap_or_default();
        if delay == 0.0 && jitter == 0.0 && cap == 0.0 && bp == 0.0 && schedule.is_empty() { return None; }
        if !schedule.is_empty() { println!("netem: cap schedule {:?} (Mbit/s, s)", schedule.iter().map(|(b, t)| (b / 1e6, *t)).collect::<Vec<_>>()); }
        println!("netem: delay {delay} ms, jitter 0..{jitter} ms, burst {bp}%x{bl}, cap {cap} Mbit/s");
        Some(Self { delay: Duration::from_micros((delay * 1000.0) as u64), jitter_ms: jitter as u64, burst_pct: bp, burst_len: bl,
            cap_bps: cap * 1e6, schedule, started: Instant::now(), burst_left: 0, link_free: Instant::now(), rng: 0x9e37_79b9_7f4a_7c15,
            heap: Default::default(), seq: 0 })
    }

    fn rand(&mut self) -> u64 { self.rng ^= self.rng << 13; self.rng ^= self.rng >> 7; self.rng ^= self.rng << 17; self.rng }

    fn push(&mut self, now: Instant, src: SocketAddr, dst: SocketAddr, data: Vec<u8>, stats: &mut Stats) {
        if self.burst_left > 0 { self.burst_left -= 1; stats.emu_dropped += 1; return; }
        // P% of packets start a burst of L drops: long-run loss is about P*L/(1+P*L/100) percent.
        if self.burst_pct > 0.0 && ((self.rand() % 1_000_000) as f64) < self.burst_pct * 10_000.0 {
            self.burst_left = self.burst_len.saturating_sub(1);
            stats.emu_dropped += 1;
            return;
        }
        if !self.schedule.is_empty() {
            let total: f64 = self.schedule.iter().map(|s| s.1).sum();
            let mut t = now.duration_since(self.started).as_secs_f64() % total.max(0.001);
            for &(b, d) in &self.schedule { if t < d { if b != self.cap_bps { println!("netem: cap -> {:.1} Mbit/s", b / 1e6); } self.cap_bps = b; break; } t -= d; }
        }
        let mut at = now;
        if self.cap_bps > 0.0 {
            let start = self.link_free.max(now);
            if start.duration_since(now) > Duration::from_millis(200) { stats.emu_dropped += 1; return; } // drop-tail
            self.link_free = start + Duration::from_secs_f64(data.len() as f64 * 8.0 / self.cap_bps);
            at = self.link_free;
        }
        let jitter = if self.jitter_ms > 0 { Duration::from_micros(self.rand() % (self.jitter_ms * 1000)) } else { Duration::ZERO };
        self.seq += 1;
        self.heap.push(std::cmp::Reverse((at + self.delay + jitter, self.seq, src, dst, data)));
    }

    fn flush(&mut self, now: Instant, net: &mut netpath::Transport) {
        while let Some(std::cmp::Reverse((t, ..))) = self.heap.peek() {
            if *t > now { break; }
            let std::cmp::Reverse((_, _, src, dst, data)) = self.heap.pop().unwrap();
            let _ = net.send(src, dst, &data);
        }
    }

    fn next(&self) -> Option<Instant> { self.heap.peek().map(|std::cmp::Reverse((t, ..))| *t) }

    fn queue_ms(&self, now: Instant) -> f64 { self.link_free.saturating_duration_since(now).as_secs_f64() * 1000.0 }
}
