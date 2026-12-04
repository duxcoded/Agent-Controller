//! Prints what str0m writes for the control session (video + data channels), so the PC's and
//! the phone's strict SDP checks match it. `cargo test --release --test sdp_shape -- --nocapture`
use std::time::Instant;
use str0m::change::SdpOffer;
use str0m::channel::{ChannelConfig, Reliability};
use str0m::media::{Direction, MediaKind};
use str0m::{Candidate, RtcConfig};

#[test]
fn control_offer_and_answer() {
    let _ = str0m::crypto::from_feature_flags().install_process_default();
    let mut phone = RtcConfig::new().clear_codecs().enable_h264(true).build(Instant::now());
    phone.add_local_candidate(Candidate::host("10.0.0.1:1000".parse().unwrap(), "udp").unwrap());
    let mut api = phone.sdp_api();
    api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    api.add_channel_with_config(ChannelConfig { label: "ctl".into(), ordered: true, reliability: Reliability::Reliable, negotiated: None, protocol: String::new() });
    api.add_channel_with_config(ChannelConfig { label: "move".into(), ordered: false, reliability: Reliability::MaxRetransmits { retransmits: 0 }, negotiated: None, protocol: String::new() });
    let (offer, _) = api.apply().unwrap();
    let o = offer.to_sdp_string();
    println!("---- offer\n{o}");
    let mut pc = RtcConfig::new().clear_codecs().enable_h264(true).build(Instant::now());
    pc.add_local_candidate(Candidate::host("10.0.0.2:2000".parse().unwrap(), "udp").unwrap());
    let answer = pc.sdp_api().accept_offer(SdpOffer::from_sdp_string(&o).unwrap()).unwrap();
    println!("---- answer\n{}", answer.to_sdp_string());
}
