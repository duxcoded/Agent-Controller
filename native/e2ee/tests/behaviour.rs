use pygg_sync_e2ee::*;
use serde_json::Value;

fn h(v:&Value)->Vec<u8>{hex::decode(v.as_str().unwrap()).unwrap()}
fn own()->Value{serde_json::from_str::<Value>(include_str!("../../../tests/fixtures/e2ee-vectors.json")).unwrap()["pygg_sync_v1"].clone()}

#[test]
fn own_vectors_are_stable(){
    let v=own();
    let f=&v["frame"];
    let fields:Vec<Vec<u8>>=f["fields_hex"].as_array().unwrap().iter().map(h).collect();
    let refs:Vec<&[u8]>=fields.iter().map(Vec::as_slice).collect();
    assert_eq!(frame(f["label"].as_str().unwrap(),&refs),h(&f["out"]));
    let m=&v["pair_mac"];
    assert_eq!(pair_mac(&h(&m["secret"]),&h(&m["transcript"])).to_vec(),h(&m["mac"]));
    let b=&v["box"];let key:[u8;16]=h(&b["key"]).try_into().unwrap();
    let (e,s)=(b["epoch"].as_u64().unwrap(),b["seq"].as_u64().unwrap());
    assert_eq!(seal_box(&key,e,s,&h(&b["aad"]),&h(&b["pt"])),h(&b["ct"]));
    assert_eq!(pad(&h(&v["pad"]["in"]),8),h(&v["pad"]["out"]));
    let k=Keys::from_bytes(&h(&v["keys"]["secret"])).unwrap();
    assert_eq!(fingerprint(&k.public()),v["keys"]["fingerprint"].as_str().unwrap());
    let w=&v["wrap"];
    let (sk_r,_)=hpke::derive_key_pair(&h(&w["ikmR"]));
    assert_eq!(hpke::open(&sk_r,&h(&w["info"]),b"",&h(&w["sealed"])).unwrap(),h(&w["content_key"]));
}

#[test]
fn seal_and_open_bind_info_aad_and_recipient(){
    let pc=Keys::generate();let other=Keys::generate();
    let sealed=hpke::seal(&pc.public().x25519,b"info",b"aad",b"run tests").unwrap();
    assert_eq!(pc.open(b"info",b"aad",&sealed).unwrap(),b"run tests");
    assert_eq!(pc.open(b"other",b"aad",&sealed),Err(Error::Open),"info is bound");
    assert_eq!(pc.open(b"info",b"other",&sealed),Err(Error::Open),"aad is bound");
    assert_eq!(other.open(b"info",b"aad",&sealed),Err(Error::Open),"only the recipient opens");
    let mut flipped=sealed.clone();*flipped.last_mut().unwrap()^=1;
    assert_eq!(pc.open(b"info",b"aad",&flipped),Err(Error::Open));
    assert_eq!(pc.open(b"info",b"aad",&sealed[..20]),Err(Error::Input));
    // Fresh ephemeral key each time: same input, different output.
    assert_ne!(sealed,hpke::seal(&pc.public().x25519,b"info",b"aad",b"run tests").unwrap());
}

#[test]
fn low_order_keys_are_refused(){
    // The all-zero X25519 public key gives an all-zero shared secret.
    assert_eq!(hpke::seal(&[0u8;32],b"",b"",b"x"),Err(Error::Key));
    let pc=Keys::generate();
    let forged=[[0u8;32].as_slice(),&[0u8;32]].concat();
    assert_eq!(pc.open(b"",b"",&forged),Err(Error::Key));
}

#[test]
fn signatures_cover_every_framed_field(){
    let phone=Keys::generate();
    let msg=frame("pygg-sync cmd-sig v1",&[b"device",b"command",b"start"]);
    let sig=phone.sign(&msg);
    let pk=phone.public().ed25519;
    assert!(verify(&pk,&msg,&sig).is_ok());
    // Moving bytes between fields changes the framing, so it does not verify.
    assert!(verify(&pk,&frame("pygg-sync cmd-sig v1",&[b"devicecommand",b"",b"start"]),&sig).is_err());
    assert!(verify(&pk,&frame("pygg-sync hb-sig v1",&[b"device",b"command",b"start"]),&sig).is_err(),"labels separate purposes");
    assert!(verify(&Keys::generate().public().ed25519,&msg,&sig).is_err());
    assert_eq!(verify(&pk,&msg,&sig[..63]),Err(Error::Signature));
}

#[test]
fn pairing_mac_needs_the_qr_secret(){
    let t=frame("pygg-sync pair v1",&[b"device",b"keys"]);
    let tag=pair_mac(b"secret from the QR",&t);
    assert!(pair_mac_ok(b"secret from the QR",&t,&tag));
    assert!(!pair_mac_ok(b"guess",&t,&tag));
    assert!(!pair_mac_ok(b"secret from the QR",&frame("pygg-sync pair v1",&[b"device",b"other keys"]),&tag));
}

#[test]
fn boxes_are_bound_to_epoch_and_seq(){
    let key=content_key();
    let ct=seal_box(&key,1,7,b"aad",b"state");
    assert_eq!(open_box(&key,1,7,b"aad",&ct).unwrap(),b"state");
    assert!(open_box(&key,1,8,b"aad",&ct).is_err(),"replayed under another seq");
    assert!(open_box(&key,2,7,b"aad",&ct).is_err());
    assert!(open_box(&content_key(),1,7,b"aad",&ct).is_err());
}

#[test]
fn padding_hides_length_within_a_bucket(){
    for n in [0usize,1,254,255,256,1000]{
        let data=vec![0u8;n];let p=pad(&data,256);
        assert_eq!(p.len()%256,0);assert!(p.len()>n);
        assert_eq!(unpad(&p).unwrap(),data.as_slice());
    }
    assert!(unpad(&[0,0,0]).is_err());assert!(unpad(&[1,2,0]).is_err());
}

#[test]
fn keys_round_trip_through_the_vault_bytes(){
    let k=Keys::generate();
    let back=Keys::from_bytes(&k.to_bytes()[..]).unwrap();
    assert_eq!(back.public(),k.public());
    assert!(Keys::from_bytes(&[0u8;63]).is_err());
    let fp=fingerprint(&k.public());
    assert_eq!(fp.len(),23);assert!(fp.split(' ').all(|g|g.len()==5&&g.bytes().all(|b|b.is_ascii_digit())));
}

#[test]
fn unframe_reverses_frame_and_rejects_anything_else(){
    let f=frame("pygg-sync pair-inner v1",&[b"Pixel 8",&[1u8;32],b""]);
    assert_eq!(unframe("pygg-sync pair-inner v1",&f,3).unwrap(),vec![b"Pixel 8".to_vec(),vec![1u8;32],vec![]]);
    assert!(unframe("pygg-sync other v1",&f,3).is_err(),"label");
    assert!(unframe("pygg-sync pair-inner v1",&f,2).is_err(),"count");
    assert!(unframe("pygg-sync pair-inner v1",&f[..f.len()-1],3).is_err(),"truncated");
    assert!(unframe("pygg-sync pair-inner v1",&[f.as_slice(),&[0]].concat(),3).is_err(),"trailing");
}
