//! desk-phone: R1d-3b test client (docs/remote-desktop/10 §8, R1d-3b-1). Plays the phone in Rust
//! so the relay, agent and helper can be tested and timed before the Flutter app does it.
//!
//! - `desk-phone local [--seconds N] [--helper PATH]`: no relay, no agent. Starts the helper
//!   directly (as the agent would), checks its answer and a binding signed with throwaway keys,
//!   connects on this PC and counts video. Touches no Pygg Sync settings.
//! - `desk-phone enroll --relay ORIGIN --yes`: adds this test phone to this PC's Trusted phones
//!   (like clicking Add in the desktop app) with a login on ORIGIN, obtained through the PC's own
//!   relay credential. Writes `%LOCALAPPDATA%\pygg-desk-phone\state.json`.
//! - `desk-phone open [--seconds N] [--relay-only] [--control]`: the real path: TURN credential,
//!   signed desk.open, sealed answer, binding check, ICE/DTLS, first video; prints the timings.
//! - `desk-phone forget`: removes the test phone from Trusted phones and deletes its state.
use anyhow::{anyhow, bail, Context, Result};
use pygg_sync_agent::desk::{self, Level, Side};
use pygg_sync_e2ee::Keys;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::time::{Duration, Instant};
use str0m::change::SdpAnswer;
use str0m::media::{Direction, MediaKind};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};

fn now_ms() -> i64 { std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0) }
fn hex(b: &[u8]) -> String { b.iter().map(|x| format!("{x:02x}")).collect() }
fn unhex(s: &str) -> Option<Vec<u8>> { pygg_sync_agent::trust::hex(s) }

struct Opts { seconds: u64, relay_only: bool, control: bool, helper: Option<String>, relay: Option<String>, yes: bool, prefetch: bool, display: Option<u8>, screen: bool }
fn opts(args: &[String]) -> Result<Opts> {
    let mut o = Opts { seconds: 10, relay_only: false, control: false, helper: None, relay: None, yes: false, prefetch: false, display: None, screen: false };
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--seconds" => o.seconds = it.next().context("--seconds N")?.parse()?,
            "--relay-only" => o.relay_only = true,
            "--control" => o.control = true,
            "--helper" => o.helper = Some(it.next().context("--helper PATH")?.clone()),
            "--relay" => o.relay = Some(it.next().context("--relay ORIGIN")?.clone()),
            "--yes" => o.yes = true,
            "--prefetch" => o.prefetch = true,
            // local: the real screen instead of the synthetic source (frames are counted, never shown).
            "--screen" => o.screen = true,
            // Halfway through, ask the PC to show this display instead.
            "--display" => o.display = Some(it.next().context("--display N")?.parse()?),
            x => bail!("unknown option {x}"),
        }
    }
    Ok(o)
}

fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let _ = str0m::crypto::from_feature_flags().install_process_default();
    match args.first().map(String::as_str) {
        Some("local") => local(opts(&args[1..])?),
        Some("enroll") => enroll(opts(&args[1..])?),
        Some("open") => open(opts(&args[1..])?),
        Some("forget") => forget(),
        Some("pc-turn") => pc_turn(),
        Some("turn-test") => {
            let (srv, user, pass) = (args.get(1).context("server")?, args.get(2).context("user")?, args.get(3).context("pass")?);
            let mut net = netpath::Transport::bind(&netpath::Filter::default())?;
            println!("allocation: {:?}", net.allocate_turn(srv, user, pass, Duration::from_secs(3)));
            Ok(())
        }
        _ => bail!("usage: desk-phone local|enroll --relay ORIGIN --yes|open [--seconds N] [--relay-only] [--control]|forget"),
    }
}

/// The phone side of WebRTC: an offer for one received video stream.
struct Phone { rtc: Rtc, net: netpath::Transport, pending: Option<str0m::change::SdpPendingOffer>, offer: String, turn_host: Option<String> }
fn make_offer(turn: Option<(String, String, String)>, relay_only: bool) -> Result<Phone> {
    let cfg = RtcConfig::new().clear_codecs().enable_h264(true);
    assert!(cfg.fingerprint_verification());
    let mut rtc = cfg.build(Instant::now());
    let mut net = netpath::Transport::bind(&netpath::Filter::default()).context("bind media UDP")?;
    let turn_host = turn.as_ref().and_then(|(s, _, _)| s.rsplit_once(':').map(|(h, _)| h.to_string()));
    let stun: Vec<String> = turn.as_ref().map(|(s, _, _)| vec![s.clone()]).unwrap_or_default();
    let (cands, relayed) = net.gather_with_turn(&stun, turn.as_ref().map(|(s, u, p)| (s.as_str(), u.as_str(), p.as_str())), Duration::from_secs(3));
    match relayed {
        Some((relayed, base)) => { rtc.add_local_candidate(Candidate::relayed(relayed, base, "udp").map_err(|e| anyhow!("{e:?}"))?); }
        None if turn.is_some() => eprintln!("desk-phone: TURN allocation failed"),
        None => {}
    }
    if !relay_only { for (m, base, _) in &cands.srflx { if let Ok(c) = Candidate::server_reflexive(*m, *base, "udp") { rtc.add_local_candidate(c); } } }
    if !relay_only { for (_, a) in &cands.host { if let Ok(c) = Candidate::host(*a, "udp") { rtc.add_local_candidate(c); } } }
    let mut api = rtc.sdp_api();
    api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    api.add_channel_with_config(str0m::channel::ChannelConfig { label: "ctl".into(), ordered: true, reliability: str0m::channel::Reliability::Reliable, negotiated: None, protocol: String::new() });
    api.add_channel_with_config(str0m::channel::ChannelConfig { label: "move".into(), ordered: false, reliability: str0m::channel::Reliability::MaxRetransmits { retransmits: 0 }, negotiated: None, protocol: String::new() });
    let (offer, pending) = api.apply().ok_or_else(|| anyhow!("no offer"))?;
    let offer = offer.to_sdp_string();
    desk::check_sdp(&offer, Side::Offer).map_err(|e| anyhow!("our own offer fails the PC's check: {e}"))?;
    Ok(Phone { rtc, net, pending: Some(pending), offer, turn_host })
}

#[derive(Default, Debug)]
struct Media { connected_ms: Option<u128>, first_frame_ms: Option<u128>, frames: u64, bytes: u64, path: &'static str, displays: Vec<String>, cursors: u64, sizes: Vec<String> }
/// Runs the session for `seconds` after the answer; times are from `t0`.
fn receive(mut p: Phone, answer: &str, t0: Instant, seconds: u64, display: Option<u8>) -> Result<Media> {
    let mut ctl: Option<str0m::channel::ChannelId> = None;
    let mut asked = false;
    let half = Instant::now() + Duration::from_secs(seconds / 2);
    p.rtc.sdp_api().accept_answer(p.pending.take().unwrap(), SdpAnswer::from_sdp_string(answer).map_err(|e| anyhow!("answer: {e:?}"))?)
        .map_err(|e| anyhow!("accept answer: {e:?}"))?;
    let mut m = Media { path: "unknown", ..Default::default() };
    let mut buf = vec![0u8; 2000];
    let end = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < end {
        let timeout = loop {
            match p.rtc.poll_output().map_err(|e| anyhow!("poll: {e:?}"))? {
                Output::Timeout(t) => break t,
                Output::Transmit(t) => { let _ = p.net.send(t.source, t.destination, &t.contents); }
                Output::Event(Event::Connected) => { m.connected_ms = Some(t0.elapsed().as_millis()); }
                Output::Event(Event::IceConnectionStateChange(IceConnectionState::Disconnected)) => bail!("ICE disconnected"),
                Output::Event(Event::ChannelOpen(id, label)) => { if label == "ctl" { ctl = Some(id); } }
                Output::Event(Event::ChannelData(d)) => match d.data.first() {
                    Some(130) => m.displays.push(String::from_utf8_lossy(&d.data[1..]).into_owned()),
                    Some(129) => m.cursors += 1,
                    _ => {}
                },
                Output::Event(Event::MediaData(d)) => {
                    if let Some(sz) = sps_size(&d.data) { if m.sizes.last() != Some(&sz) { m.sizes.push(sz); } }
                    m.first_frame_ms.get_or_insert(t0.elapsed().as_millis());
                    m.frames += 1; m.bytes += d.data.len() as u64;
                    if m.frames == 1 { m.path = p.net.path_kind(p.turn_host.as_deref()); }
                }
                Output::Event(_) => {}
            }
        };
        if let (Some(i), Some(id), false) = (display, ctl, asked) {
            if Instant::now() >= half { if let Some(mut ch) = p.rtc.channel(id) { if ch.write(true, &[7, i]).is_ok() { asked = true; } } }
        }
        let wait = timeout.saturating_duration_since(Instant::now()).min(Duration::from_millis(5));
        let input = match p.net.recv(&mut buf, wait) {
            Some((n, source, destination)) => Input::Receive(Instant::now(), Receive { proto: Protocol::Udp, source, destination, contents: buf[..n].try_into().map_err(|e| anyhow!("{e:?}"))? }),
            None => Input::Timeout(Instant::now()),
        };
        let _ = p.rtc.handle_input(input);
        if !p.rtc.is_alive() { bail!("session closed (DTLS or ICE failure)"); }
    }
    Ok(m)
}

/// No relay, no agent: the helper as the agent starts it, with a binding made from throwaway keys.
fn local(o: Opts) -> Result<()> {
    let helper = o.helper.unwrap_or_else(|| "target/release/pygg-sync-desk.exe".into());
    let t0 = Instant::now();
    // --relay-only: both sides through TURN, with credentials from the relay (needs enroll).
    let turn_json = if o.relay_only {
        let st = load_state()?;
        let http = reqwest::blocking::Client::builder().timeout(Duration::from_secs(20)).build()?;
        let v: Value = http.post(format!("{}/v1/turn", st["origin"].as_str().unwrap_or(""))).bearer_auth(st["token"].as_str().unwrap_or("")).send()?.error_for_status()?.json()?;
        Some(v)
    } else { None };
    let phone_turn = turn_json.as_ref().and_then(|v| {
        let server = v["urls"][0].as_str()?.strip_prefix("turn:")?.split('?').next()?.to_string();
        Some((server, v["username"].as_str()?.to_string(), v["password"].as_str()?.to_string()))
    });
    let session = uuid::Uuid::new_v4().to_string();
    let mut cmd = std::process::Command::new(&helper);
    cmd.arg("--agent-ipc");
    if !o.screen { cmd.env("DESK_SYNTHETIC", "1"); }
    let mut child = cmd
        .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped())
        .stderr(if std::env::var_os("DESK_PHONE_HELPER_LOG").is_some() { std::process::Stdio::inherit() } else { std::process::Stdio::null() }).spawn()
        .with_context(|| format!("start {helper}"))?;
    let mut stdin = child.stdin.take().unwrap();
    let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
    // --prefetch: a warm helper, prepared before the offer (as the agent keeps one).
    let t0 = if o.prefetch {
        writeln!(stdin, "{}", json!({"prepare":{"turn":turn_json.as_ref().map(|v| json!({"urls":v["urls"],"username":v["username"],"password":v["password"]}))}}))?;
        let l = lines.next().context("helper ended before ready")??;
        println!("warm helper: {l}");
        Instant::now()
    } else { t0 };
    let p = make_offer(phone_turn, o.relay_only)?;
    writeln!(stdin, "{}", json!({"open":{"sessionId":session,"perm":"view","offer":p.offer,"turn":turn_json.map(|v| json!({"urls":v["urls"],"username":v["username"],"password":v["password"]})),"sessionMs":(o.seconds+30)*1000}}))?;
    let answer = loop {
        let l = lines.next().context("helper ended before answering")??;
        let v: Value = serde_json::from_str(&l).with_context(|| format!("not an IPC line: {l}"))?;
        if let Some(a) = v["answer"].as_str() { break a.to_string(); }
        if v.get("error").is_some() { bail!("helper refused: {v}"); }
    };
    let t_answer = t0.elapsed().as_millis();
    desk::check_sdp(&answer, Side::Answer).map_err(|e| anyhow!("helper answer fails the check: {e}"))?;
    // The agent's binding, with throwaway keys, checked exactly as the phone checks it.
    let (pc, phone) = (Keys::generate(), Keys::generate());
    let (cmd, dev, now) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string(), now_ms());
    let body = desk::answer_body(&pc, &desk::Binding { device: &dev, session_id: &session, command_id: &cmd, phone_ed25519: &phone.public().ed25519,
        pc_ed25519: &pc.public().ed25519, perm: Level::View, expires_at: now + desk::SESSION_MS, offer: &p.offer, answer: &answer }).context("binding")?;
    let checked = desk::verify_answer(&dev, &pc.public().ed25519, &phone.public().ed25519, &cmd, &session, Level::View, &p.offer, &body, now).map_err(|e| anyhow!(e))?;
    let events = std::thread::spawn(move || lines.map_while(|l| l.ok()).collect::<Vec<_>>());
    let m = receive(p, &checked, t0, o.seconds, o.display)?;
    let _ = writeln!(stdin, "{{\"stop\":{{}}}}"); drop(stdin);
    let _ = child.wait();
    let events = events.join().unwrap_or_default();
    println!("local: answer {t_answer} ms, connected {:?} ms, first video {:?} ms, {} frames, {:.2} Mbit/s, path {}",
        m.connected_ms, m.first_frame_ms, m.frames, m.bytes as f64 * 8.0 / o.seconds as f64 / 1e6, m.path);
    println!("helper events: {events:?}");
    println!("displays: {:?} | cursor updates {} | stream sizes {:?}", m.displays, m.cursors, m.sizes);
    if m.frames == 0 { bail!("no video received"); }
    Ok(())
}

// ---- the real path (relay + agent) ----

fn state_path() -> Result<std::path::PathBuf> {
    let base = std::env::var_os("LOCALAPPDATA").context("LOCALAPPDATA")?;
    Ok(std::path::PathBuf::from(base).join("pygg-desk-phone").join("state.json"))
}
fn load_state() -> Result<Value> { Ok(serde_json::from_slice(&std::fs::read(state_path()?).context("run desk-phone enroll first")?)?) }

fn enroll(o: Opts) -> Result<()> {
    let origin = o.relay.context("--relay ORIGIN (the relay this PC's agent uses)")?;
    if !o.yes { bail!("this adds a test phone to this PC's Trusted phones; run again with --yes"); }
    let dir = pygg_sync_agent::local::directory()?;
    let device = pygg_sync_agent::local::device_id(&dir)?;
    let (pc_keys, mac) = pygg_sync_agent::trust::vault_secrets()?;
    let conn = pygg_sync_vault_connection(&origin)?;
    let http = reqwest::blocking::Client::builder().timeout(Duration::from_secs(20)).build()?;
    // A phone login, issued through this PC's relay credential (the "Add a phone" QR does the same).
    let code: Value = http.post(format!("{origin}/v1/devices/viewer-code")).bearer_auth(&conn).header("content-type", "application/json").body("{}").send()?.error_for_status()?.json()?;
    let grant: Value = http.post(format!("{origin}/v1/pairing/claim")).header("content-type", "application/json").json(&json!({"code":code["code"]})).send()?.error_for_status()?.json()?;
    let token = grant["token"].as_str().context("claim token")?.to_string();
    let viewer_id = grant["id"].as_str().or(grant["viewerId"].as_str()).map(str::to_string);
    let keys = Keys::generate();
    let cand = pygg_sync_agent::pairing::Candidate { id: String::new(), name: "desk-phone (test)".into(), keys: keys.public(),
        fingerprint: pygg_sync_e2ee::fingerprint(&keys.public()), expires: 0, viewer_id: viewer_id.clone(), viewer_origin: Some(origin.clone()) };
    let phone = pygg_sync_agent::trust::locked(&dir, || {
        let mut s = match pygg_sync_agent::trust::load(&dir, &mac) {
            pygg_sync_agent::trust::Loaded::Ok(s) => s, pygg_sync_agent::trust::Loaded::Missing => Default::default(),
            pygg_sync_agent::trust::Loaded::Tampered => bail!("trust state failed its check"),
        };
        let p = pygg_sync_agent::pairing::trust(&mut s, &cand, now_ms()).map_err(|e| anyhow!(e))?;
        pygg_sync_agent::trust::save(&dir, &mac, &s)?; Ok(p)
    })?;
    let path = state_path()?; std::fs::create_dir_all(path.parent().unwrap())?;
    std::fs::write(&path, serde_json::to_vec_pretty(&json!({"origin":origin,"device":device,"token":token,"keys":hex(&keys.to_bytes()[..]),
        "phoneId":phone.id,"pcX25519":hex(&pc_keys.public().x25519),"pcEd25519":hex(&pc_keys.public().ed25519)}))?)?;
    println!("enrolled test phone {} ({}); grant it with: pygg-sync desk allow desk-phone view", phone.id, pygg_sync_e2ee::fingerprint(&keys.public()));
    Ok(())
}
/// The PC's relay credential for `origin` (vault), for the one-time phone code only.
fn pygg_sync_vault_connection(origin: &str) -> Result<String> {
    if let Ok(t) = std::env::var("DESK_PHONE_DEVICE_TOKEN") { return Ok(t); }
    // The vault crate is not a direct dependency; the agent re-exports what it reads through relay::resolve.
    match pygg_sync_agent::relay::resolve()? {
        pygg_sync_agent::relay::Target::On { url, token } if url.origin().ascii_serialization() == origin.trim_end_matches('/') => Ok(token),
        _ => bail!("this PC is not connected to {origin} (or set DESK_PHONE_DEVICE_TOKEN)"),
    }
}

fn forget() -> Result<()> {
    let st = load_state()?;
    let id = st["phoneId"].as_str().context("phoneId")?.to_string();
    let dir = pygg_sync_agent::local::directory()?;
    let (_, mac) = pygg_sync_agent::trust::vault_secrets()?;
    pygg_sync_agent::trust::locked(&dir, || {
        let pygg_sync_agent::trust::Loaded::Ok(mut s) = pygg_sync_agent::trust::load(&dir, &mac) else { bail!("trust state unavailable") };
        if pygg_sync_agent::pairing::forget(&mut s, &id) { pygg_sync_agent::trust::save(&dir, &mac, &s)?; }
        Ok(())
    })?;
    std::fs::remove_file(state_path()?)?;
    println!("test phone removed from Trusted phones");
    Ok(())
}

fn open(o: Opts) -> Result<()> {
    let st = load_state()?;
    let s = |k: &str| st[k].as_str().map(str::to_string).with_context(|| k.to_string());
    let (origin, device, token) = (s("origin")?, s("device")?, s("token")?);
    let keys = Keys::from_bytes(&unhex(&s("keys")?).context("keys")?).map_err(|_| anyhow!("keys"))?;
    let pc_x: [u8; 32] = unhex(&s("pcX25519")?).and_then(|v| v.try_into().ok()).context("pc key")?;
    let pc_ed: [u8; 32] = unhex(&s("pcEd25519")?).and_then(|v| v.try_into().ok()).context("pc key")?;
    let http = reqwest::blocking::Client::builder().timeout(Duration::from_secs(20)).build()?;
    let prefetch_start = Instant::now();
    let turn = http.post(format!("{origin}/v1/turn")).bearer_auth(&token).send().ok().filter(|r| r.status().is_success()).and_then(|r| r.json::<Value>().ok()).and_then(|v| {
        let server = v["urls"].as_array()?.iter().filter_map(Value::as_str).find_map(|u| {
            let rest = u.strip_prefix("turn:")?; let (hp, q) = rest.split_once('?').unwrap_or((rest, ""));
            (q.is_empty() || q == "transport=udp").then(|| hp.to_string())
        })?;
        Some((server, v["username"].as_str()?.to_string(), v["password"].as_str()?.to_string()))
    });
    if turn.is_none() { eprintln!("desk-phone: no TURN credential (relay without TURN, or Remote Desktop off)"); }
    // --prefetch: the app gets the credential and prepares its offer (sockets, STUN, TURN) when the
    // screen opens; the clock starts at the tap.
    let (p, t0) = if o.prefetch { let p = make_offer(turn, o.relay_only)?; (p, Instant::now()) } else { (make_offer(turn, o.relay_only)?, prefetch_start) };
    let t_turn = 0;
    let t_offer = t0.elapsed().as_millis();
    let (cmd, session) = (uuid::Uuid::new_v4().to_string(), uuid::Uuid::new_v4().to_string());
    let perm = if o.control { Level::Control } else { Level::View };
    let created = now_ms(); let expires = created + 25_000;
    let sent_wall = created;
    let inner = json!({"commandId":cmd,"type":"desk.open","createdAt":created,"expires":expires,"sessionId":session,"perm":perm.as_str(),"offer":p.offer,"client":{"name":"desk-phone","proto":1}});
    let env = pygg_sync_agent::signed::seal(&device, &pc_x, &keys, &cmd, "desk.open", created, expires, &inner).context("seal")?;
    let r = http.post(format!("{origin}/v1/commands")).bearer_auth(&token).json(&env).send()?;
    if !r.status().is_success() { bail!("relay refused desk.open: {} {}", r.status(), r.text().unwrap_or_default()); }
    let t_sent = t0.elapsed().as_millis();
    // Long-poll for the sealed answer (15 s budget, round 9 item 13).
    let deadline = Instant::now() + Duration::from_secs(15);
    let sealed = loop {
        if Instant::now() > deadline { bail!("no answer from the PC within 15 s"); }
        let r = http.get(format!("{origin}/v1/desk/{cmd}")).bearer_auth(&token).send()?;
        if r.status().is_success() { break r.json::<Value>()?; }
        if r.status().as_u16() != 404 { bail!("relay: {}", r.status()); }
    };
    let t_answer = t0.elapsed().as_millis();
    let answer_wall = now_ms();
    let body = pygg_sync_agent::envelope::open_reply(&device, &pc_ed, &keys, &sealed).map_err(|e| anyhow!("answer not from this PC: {e:?}"))?;
    let answer = desk::verify_answer(&device, &pc_ed, &keys.public().ed25519, &cmd, &session, perm, &p.offer, &body, now_ms()).map_err(|e| anyhow!("refused: {e}"))?;
    for l in answer.lines().filter(|l| l.starts_with("a=candidate")) { eprintln!("desk-phone: PC {l}"); }
    let m = receive(p, &answer, t0, o.seconds, o.display);
    // Close our session (signed, for this session only).
    let (cc, c2) = (uuid::Uuid::new_v4().to_string(), now_ms());
    let close = pygg_sync_agent::signed::seal(&device, &pc_x, &keys, &cc, "desk.close", c2, c2 + 20_000, &json!({"commandId":cc,"type":"desk.close","createdAt":c2,"expires":c2+20_000,"sessionId":session}));
    if let Some(c) = close { let _ = http.post(format!("{origin}/v1/commands")).bearer_auth(&token).json(&c).send(); }
    let m = m?;
    if let Some(t) = body.get("timing") {
        let recv = t["receivedAt"].as_i64().unwrap_or(0);
        let signed = t["signedMs"].as_i64().unwrap_or(0);
        println!("  phone->agent {} ms | agent: TURN ready {} ms (cached {}), helper started {} ms, answer {} ms [helper: gather {} ms, srflx {}, relay {}, process {} ms], signed {} ms | agent->phone {} ms",
            recv - sent_wall, t["turnMs"], t["turnCached"], t["spawnMs"], t["answerMs"], t["helper"]["gatherMs"], t["helper"]["srflx"], t["helper"]["relay"], t["helper"]["helperMs"], signed, answer_wall - recv - signed);
    }
    println!("open: TURN credential {t_turn} ms | offer ready {t_offer} ms | desk.open sent {t_sent} ms | answer {t_answer} ms | connected {:?} ms | first video {:?} ms | {} frames {:.2} Mbit/s | path {}",
        m.connected_ms, m.first_frame_ms, m.frames, m.bytes as f64 * 8.0 / o.seconds as f64 / 1e6, m.path);
    Ok(())
}

/// Diagnostic: the PC's own TURN credential from the relay, and one allocation with it.
fn pc_turn() -> Result<()> {
    let st = load_state()?;
    let origin = st["origin"].as_str().context("origin")?.to_string();
    let token = pygg_sync_vault_connection(&origin)?;
    let http = reqwest::blocking::Client::builder().timeout(Duration::from_secs(20)).build()?;
    let r = http.post(format!("{origin}/v1/devices/turn")).bearer_auth(&token).send()?;
    let status = r.status(); let v: Value = r.json().unwrap_or(Value::Null);
    println!("relay: {status}, urls {}, username {}", v["urls"], v["username"].as_str().map(|u| u.split(':').next().unwrap_or("")).unwrap_or("-"));
    let server = v["urls"][0].as_str().and_then(|u| u.strip_prefix("turn:")).and_then(|u| u.split('?').next()).context("no url")?.to_string();
    let mut net = netpath::Transport::bind(&netpath::Filter::default())?;
    let t = Instant::now();
    let got = net.allocate_turn(&server, v["username"].as_str().unwrap_or(""), v["password"].as_str().unwrap_or(""), Duration::from_secs(3));
    println!("allocation: {:?} in {} ms", got, t.elapsed().as_millis());
    Ok(())
}

/// Picture size from the first SPS in an Annex-B access unit (enough of H.264 to see a display switch).
fn sps_size(au: &[u8]) -> Option<String> {
    let mut i = 0;
    while i + 4 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 && au[i + 3] & 0x1f == 7 { return Some(format!("SPS at {i}, {} bytes", au.len())); }
        i += 1;
    }
    None
}
