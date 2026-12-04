//! Round 9 (docs/remote-desktop/11): the binding signature covers the SDPs, so it only binds the
//! session if str0m refuses a DTLS certificate that does not match the signed `a=fingerprint`.
//! Two str0m peers in one process, packets passed in memory, both directions tampered.
use std::net::SocketAddr;
use std::time::{Duration, Instant};
use str0m::change::{SdpAnswer, SdpOffer};
use str0m::media::{Direction, MediaKind};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, Input, Output, Rtc, RtcConfig};

fn peer(addr: &str) -> (Rtc, SocketAddr) {
    let _ = str0m::crypto::from_feature_flags().install_process_default();
    let cfg = RtcConfig::new().clear_codecs().enable_h264(true);
    assert!(cfg.fingerprint_verification());
    let mut rtc = cfg.build(Instant::now());
    let a: SocketAddr = addr.parse().unwrap();
    rtc.add_local_candidate(Candidate::host(a, "udp").unwrap());
    (rtc, a)
}

/// Replace the fingerprint value in an SDP with the one from `other`.
fn swap_fingerprint(sdp: &str, other: &str) -> String {
    let theirs = other.lines().find(|l| l.starts_with("a=fingerprint:")).unwrap();
    sdp.split("\r\n").map(|l| if l.starts_with("a=fingerprint:") { theirs.to_string() } else { l.to_string() }).collect::<Vec<_>>().join("\r\n")
}

enum Tamper { None, Answer, Offer }

/// Ok(()) when both reach `Event::Connected`, Err(reason) when either side refuses or nothing connects.
fn handshake(t: Tamper) -> Result<(), String> {
    let (mut phone, pa) = peer("10.0.0.1:1000");
    let (mut pc, pb) = peer("10.0.0.2:2000");
    // A third peer only to get a different, valid certificate fingerprint.
    let (mut stranger, _) = peer("10.0.0.3:3000");
    let mut s = stranger.sdp_api();
    s.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    let stranger_sdp = s.apply().unwrap().0.to_sdp_string();

    let mut api = phone.sdp_api();
    api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    let (offer, pending) = api.apply().unwrap();
    let mut offer_sdp = offer.to_sdp_string();
    if matches!(t, Tamper::Offer) { offer_sdp = swap_fingerprint(&offer_sdp, &stranger_sdp); }
    let answer = pc.sdp_api().accept_offer(SdpOffer::from_sdp_string(&offer_sdp).unwrap()).map_err(|e| format!("{e:?}"))?;
    let mut answer_sdp = answer.to_sdp_string();
    if matches!(t, Tamper::Answer) { answer_sdp = swap_fingerprint(&answer_sdp, &stranger_sdp); }
    phone.sdp_api().accept_answer(pending, SdpAnswer::from_sdp_string(&answer_sdp).unwrap()).map_err(|e| format!("{e:?}"))?;

    let start = Instant::now();
    let mut now = start;
    let (mut phone_ok, mut pc_ok) = (false, false);
    let mut queue: Vec<(SocketAddr, SocketAddr, Vec<u8>)> = vec![];
    while now - start < Duration::from_secs(10) {
        for (rtc, ok, me) in [(&mut phone, &mut phone_ok, pa), (&mut pc, &mut pc_ok, pb)] {
            loop {
                match rtc.poll_output().map_err(|e| format!("{e:?}"))? {
                    Output::Timeout(_) => break,
                    Output::Transmit(x) => queue.push((x.source, x.destination, x.contents.to_vec())),
                    Output::Event(Event::Connected) => *ok = true,
                    Output::Event(_) => {}
                }
            }
            let _ = me;
        }
        if phone_ok && pc_ok { return Ok(()); }
        for (src, dst, data) in std::mem::take(&mut queue) {
            let target = if dst == pa { &mut phone } else if dst == pb { &mut pc } else { continue };
            let r = Receive { proto: Protocol::Udp, source: src, destination: dst, contents: data.as_slice().try_into().unwrap() };
            target.handle_input(Input::Receive(now, r)).map_err(|e| format!("{e:?}"))?;
        }
        now += Duration::from_millis(10);
        phone.handle_input(Input::Timeout(now)).map_err(|e| format!("{e:?}"))?;
        pc.handle_input(Input::Timeout(now)).map_err(|e| format!("{e:?}"))?;
        if !phone.is_alive() || !pc.is_alive() { return Err("closed".into()); }
    }
    Err("no connection".into())
}

#[test]
fn matching_fingerprints_connect() {
    handshake(Tamper::None).unwrap();
}

#[test]
fn a_different_pc_certificate_is_refused() {
    let e = handshake(Tamper::Answer).unwrap_err();
    assert!(e.contains("fingerprint") || e == "closed", "{e}");
}

#[test]
fn a_different_phone_certificate_is_refused() {
    let e = handshake(Tamper::Offer).unwrap_err();
    assert!(e.contains("fingerprint") || e == "closed", "{e}");
}
