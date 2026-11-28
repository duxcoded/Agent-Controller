use pygg_sync_agent::{pairing::{self,Pairing,Rejected},trust::{self,Loaded,State}};
use pygg_sync_e2ee::{frame,unframe,Keys};

const DEVICE:&str="5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f";
const NOW:i64=1_800_000_000_000;

fn setup()->(Keys,Pairing){let pc=Keys::generate();let p=Pairing::new(DEVICE,pc.public()).unwrap();(pc,p)}

#[test]
fn a_scanned_qr_pairs_once_and_waits_for_the_click(){
    let (pc,p)=setup();
    let qr=p.offer(NOW);
    assert!(qr.starts_with(pairing::QR_PREFIX)&&qr.len()<260,"fits a QR: {}",qr.len());
    let scanned=pairing::scan(&qr).unwrap();
    assert_eq!(scanned.pc,pc.public(),"the phone pins the PC keys read off the screen");
    let phone=Keys::generate();
    let req=pairing::request(&scanned,&phone,"Pixel 8").unwrap();
    let c=p.receive(&pc,&req,NOW+1000).unwrap();
    assert_eq!((c.name.as_str(),c.keys),("Pixel 8",phone.public()));
    assert_eq!(c.fingerprint,pygg_sync_e2ee::fingerprint(&phone.public()));
    // Nothing is trusted yet; the same QR cannot be used again.
    assert_eq!(p.receive(&pc,&req,NOW+2000),Err(Rejected::Used));
    assert_eq!(p.candidates(NOW+2000).len(),1);
    let accepted=p.confirm(&c.id,true,NOW+3000).unwrap();
    let mut state=State::default();
    pairing::trust(&mut state,&accepted,NOW).unwrap();
    assert!(state.required&&state.epoch==1&&state.phones.len()==1);
    // The same phone again: still one entry, a new epoch.
    pairing::trust(&mut state,&accepted,NOW).unwrap();
    assert!(state.phones.len()==1&&state.epoch==2);
    assert!(p.candidates(NOW+3000).is_empty());
}

const RELAY:&str="https://relay.example.com";
fn candidate(p:&Pairing,pc:&Keys,phone:&Keys,name:&str,viewer:Option<(&str,&str)>)->pairing::Candidate{
    let c=p.receive(pc,&pairing::request(&pairing::scan(&p.offer(NOW)).unwrap(),phone,name).unwrap(),NOW).unwrap();
    if let Some((v,o))=viewer{p.set_viewer(&c.id,v,o);}
    p.confirm(&c.id,true,NOW).unwrap()
}

#[test]
fn a_trusted_phone_pairing_again_takes_its_new_relay_login(){
    let (pc,p)=setup();let phone=Keys::generate();let mut state=State::default();
    let first=pairing::trust(&mut state,&candidate(&p,&pc,&phone,"Pixel 8",Some(("paired-old",RELAY))),NOW).unwrap();
    assert_eq!((first.viewer_id.as_deref(),first.viewer_origin.as_deref()),(Some("paired-old"),Some(RELAY)));
    // Signed out of the relay, signed in again: a new login pairs the same keys.
    let again=pairing::trust(&mut state,&candidate(&p,&pc,&phone,"Pixel 8 Pro",Some(("paired-new",&format!("{RELAY}/")))),NOW+1).unwrap();
    assert_eq!(state.phones.len(),1);
    assert_eq!((again.id.as_str(),again.name.as_str(),again.viewer_id.as_deref(),again.viewer_origin.as_deref()),(first.id.as_str(),"Pixel 8 Pro",Some("paired-new"),Some(RELAY)));
    assert_eq!(state.phones[0],again);assert_eq!(state.epoch,2);
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,RELAY),Some(vec!["paired-new".to_string()]));
    // A request without a login (older relay) keeps the login it had.
    pairing::trust(&mut state,&candidate(&p,&pc,&phone,"Pixel 8 Pro",None),NOW+2).unwrap();
    assert_eq!((state.phones[0].viewer_id.as_deref(),state.epoch),(Some("paired-new"),3));
}

#[test]
fn relay_logins_count_only_on_their_own_relay(){
    let (pc,p)=setup();let mut state=State::default();
    let a=pairing::trust(&mut state,&candidate(&p,&pc,&Keys::generate(),"A",Some(("paired-a",RELAY))),NOW).unwrap();
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,"https://RELAY.example.com:443/v1/devices/heartbeat"),Some(vec!["paired-a".to_string()]),"same origin in another spelling");
    // Moved to another relay ("Use another code"): no filter, so every phone can find the PC and pair again.
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,"https://other.example.com"),None);
    assert_eq!(pairing::sign_out_login(&a,"https://other.example.com"),None,"never sign out another relay's login");
    assert_eq!(pairing::sign_out_login(&a,RELAY).as_deref(),Some("paired-a"));
    // One phone without a login on this relay: no filter either.
    let b=pairing::trust(&mut state,&candidate(&p,&pc,&Keys::generate(),"B",Some(("paired-b","https://other.example.com"))),NOW).unwrap();
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,RELAY),None);
    pairing::trust(&mut state,&candidate(&p,&pc,&Keys::generate(),"B",Some(("paired-b2",RELAY))),NOW).unwrap();
    assert!(pairing::forget(&mut state,&b.id));
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,RELAY).map(|v|v.len()),Some(2));
    assert_eq!(pygg_sync_agent::signed::viewers_on(&State::default(),RELAY),None);
}

#[test]
fn a_trust_file_from_before_relay_origins_still_loads_and_its_logins_stay_unused(){
    // Written by the previous version: viewerId without viewerOrigin, MAC over the exact text.
    let dir=tempfile::tempdir().unwrap();let key=[5u8;32];let phone=Keys::generate().public();
    let text=format!(r#"{{"epoch":3,"required":true,"phones":[{{"id":"p1","name":"Pixel 8","x25519":"{}","ed25519":"{}","addedAt":1,"viewerId":"paired-old"}}]}}"#,trust::to_hex(&phone.x25519),trust::to_hex(&phone.ed25519));
    let tag=pygg_sync_e2ee::mac(&key,&frame("pygg-sync trust v1",&[text.as_bytes()]));
    std::fs::write(trust::path(dir.path()),serde_json::to_vec(&serde_json::json!({"state":text,"tag":trust::to_hex(&tag)})).unwrap()).unwrap();
    let Loaded::Ok(mut state)=trust::load(dir.path(),&key)else{panic!("old file must verify")};
    assert_eq!((state.phones[0].viewer_id.as_deref(),state.phones[0].viewer_origin.as_deref()),(Some("paired-old"),None));
    // Unknown relay: not sent as a filter, not signed out anywhere.
    assert_eq!(pygg_sync_agent::signed::viewers_on(&state,RELAY),None);
    assert_eq!(pairing::sign_out_login(&state.phones[0],RELAY),None);
    // Loading again (anchor adopted on first load) still verifies; saving writes the new field only once set.
    assert!(matches!(trust::load(dir.path(),&key),Loaded::Ok(_)));
    state.phones[0].viewer_origin=Some(RELAY.into());state.epoch+=1;
    trust::save(dir.path(),&key,&state).unwrap();
    assert_eq!(trust::load(dir.path(),&key),Loaded::Ok(state.clone()));
    assert!(std::fs::read_to_string(trust::path(dir.path())).unwrap().contains("viewerOrigin"));
}

#[test]
fn a_relay_cannot_swap_keys_or_guess_the_secret(){
    let (pc,p)=setup();
    let scanned=pairing::scan(&p.offer(NOW)).unwrap();
    let phone=Keys::generate();let relay=Keys::generate();
    // The relay replaces the phone's request with its own keys: it does not know the QR secret.
    let mut guessed=pairing::scan(&p.offer(NOW)).unwrap();guessed.secret=[0u8;32];guessed.nonce=scanned.nonce;
    let forged=pairing::request(&guessed,&relay,"Pixel 8").unwrap();
    assert_eq!(p.receive(&pc,&forged,NOW),Err(Rejected::Mac));
    // Re-sealing the real phone's MAC and signature around the relay's keys fails too.
    let real=pairing::request(&scanned,&phone,"Pixel 8").unwrap();
    let f=unframe("pygg-sync pair-req v1",&real,4).unwrap();
    let swapped_inner=frame("pygg-sync pair-inner v1",&[b"Pixel 8",&relay.public().x25519,&relay.public().ed25519]);
    let info=frame("pygg-sync pair-seal v1",&[uuid::Uuid::parse_str(DEVICE).unwrap().as_bytes(),&scanned.nonce]);
    let resealed=pygg_sync_e2ee::hpke::seal(&pc.public().x25519,&info,b"",&swapped_inner).unwrap();
    let swapped=frame("pygg-sync pair-req v1",&[&f[0],&resealed,&f[2],&f[3]]);
    assert_eq!(p.receive(&pc,&swapped,NOW),Err(Rejected::Mac));
    // A renamed phone (same keys) also fails: the name is in the transcript.
    let renamed_inner=frame("pygg-sync pair-inner v1",&[b"Attacker",&phone.public().x25519,&phone.public().ed25519]);
    let renamed=frame("pygg-sync pair-req v1",&[&f[0],&pygg_sync_e2ee::hpke::seal(&pc.public().x25519,&info,b"",&renamed_inner).unwrap(),&f[2],&f[3]]);
    assert_eq!(p.receive(&pc,&renamed,NOW),Err(Rejected::Mac));
    // The untouched request still works afterwards: failed attempts do not use up the offer.
    assert!(p.receive(&pc,&real,NOW).is_ok());
}

#[test]
fn only_live_offers_from_this_pc_are_accepted(){
    let (pc,p)=setup();
    let phone=Keys::generate();
    let scanned=pairing::scan(&p.offer(NOW)).unwrap();
    let req=pairing::request(&scanned,&phone,"Pixel 8").unwrap();
    assert_eq!(p.receive(&pc,&req,NOW+pairing::OFFER_TTL_MS+1),Err(Rejected::Expired));
    // Another PC's QR.
    let (_,other)=setup();
    let foreign=pairing::request(&pairing::scan(&other.offer(NOW)).unwrap(),&phone,"Pixel 8").unwrap();
    assert_eq!(p.receive(&pc,&foreign,NOW),Err(Rejected::UnknownOffer));
    assert_eq!(p.receive(&pc,b"junk",NOW),Err(Rejected::Malformed));
    assert!(pairing::scan("pygg-sync:pair:1:AAAA").is_none());
    // At most 4 live offers.
    for _ in 0..6{p.offer(NOW);}
    assert_eq!(p.receive(&pc,&req,NOW),Err(Rejected::UnknownOffer),"oldest offer dropped");
}

#[test]
fn declining_trusts_nothing(){
    let (pc,p)=setup();
    let req=pairing::request(&pairing::scan(&p.offer(NOW)).unwrap(),&Keys::generate(),"Unknown phone").unwrap();
    let c=p.receive(&pc,&req,NOW).unwrap();
    assert!(p.confirm(&c.id,false,NOW).is_none());
    assert!(p.candidates(NOW).is_empty());
}

#[test]
fn the_trust_file_detects_edits_and_keeps_required(){
    let dir=tempfile::tempdir().unwrap();let key=[5u8;32];
    assert_eq!(trust::load(dir.path(),&key),Loaded::Missing);
    let (pc,p)=setup();
    let c=p.receive(&pc,&pairing::request(&pairing::scan(&p.offer(NOW)).unwrap(),&Keys::generate(),"Pixel 8").unwrap(),NOW).unwrap();
    let mut state=State::default();
    let phone=pairing::trust(&mut state,&c,NOW).unwrap();
    trust::save(dir.path(),&key,&state).unwrap();
    assert_eq!(trust::load(dir.path(),&key),Loaded::Ok(state.clone()));
    assert_eq!(trust::load(dir.path(),&[6u8;32]),Loaded::Tampered,"another key");
    // A process that adds a phone or clears "required" by editing the file is caught.
    let raw=std::fs::read_to_string(trust::path(dir.path())).unwrap();
    std::fs::write(trust::path(dir.path()),raw.replace("\\\"required\\\":true","\\\"required\\\":false")).unwrap();
    assert_eq!(trust::load(dir.path(),&key),Loaded::Tampered);
    // Removing the last phone keeps "required" and moves to a new epoch.
    assert!(pairing::forget(&mut state,&phone.id));
    assert!(state.required&&state.phones.is_empty()&&state.epoch==2);
    assert!(!pairing::forget(&mut state,&phone.id));
}

#[test]
fn the_shared_pairing_vector_is_accepted_by_the_pc(){
    // tests/fixtures/e2ee-vectors.json "pairing_v1": what the phone app must produce byte for byte.
    let v:serde_json::Value=serde_json::from_str(include_str!("../../../tests/fixtures/e2ee-vectors.json")).unwrap();
    let v=&v["pairing_v1"];let h=|k:&str|trust::hex(v[k].as_str().unwrap()).unwrap();
    let pc=Keys::from_bytes(&h("pc_secret_keys")).unwrap();
    let p=Pairing::new(v["device_id"].as_str().unwrap(),pc.public()).unwrap();
    let expires=v["expires"].as_i64().unwrap();
    assert_eq!(p.offer_with(h("secret").try_into().unwrap(),h("nonce").try_into().unwrap(),expires),v["qr"].as_str().unwrap());
    let body=pairing::unb64(v["body_base64url"].as_str().unwrap()).unwrap();
    assert_eq!(body,h("body"));
    let c=p.receive(&pc,&body,expires-1000).unwrap();
    assert_eq!(c.name,v["name"].as_str().unwrap());
    assert_eq!(c.fingerprint,v["phone_fingerprint"].as_str().unwrap());
}

#[test]
fn a_deleted_or_older_trust_file_after_pairing_reads_as_tampered(){
    use pygg_sync_agent::trust::{self,Loaded,State};
    let dir=tempfile::tempdir().unwrap();let key=vec![5;32];
    assert_eq!(trust::load(dir.path(),&key),Loaded::Missing,"never paired");
    let first=State{epoch:1,required:true,phones:vec![]};
    trust::save(dir.path(),&key,&first).unwrap();
    let old=std::fs::read(trust::path(dir.path())).unwrap();
    trust::save(dir.path(),&key,&State{epoch:2,..first.clone()}).unwrap();
    assert!(matches!(trust::load(dir.path(),&key),Loaded::Ok(s) if s.epoch==2));
    // Put an older valid copy back: refused.
    std::fs::write(trust::path(dir.path()),&old).unwrap();
    assert_eq!(trust::load(dir.path(),&key),Loaded::Tampered);
    // Delete it: signatures stay required (tampered, not "never paired").
    std::fs::remove_file(trust::path(dir.path())).unwrap();
    assert_eq!(trust::load(dir.path(),&key),Loaded::Tampered);
}
