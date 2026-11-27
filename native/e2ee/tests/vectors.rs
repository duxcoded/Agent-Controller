use pygg_sync_e2ee::{hpke,verify,Keys};
use serde_json::Value;

fn h(v:&Value)->Vec<u8>{hex::decode(v.as_str().unwrap()).unwrap()}
fn vectors()->Value{serde_json::from_str(include_str!("../../../tests/fixtures/e2ee-vectors.json")).unwrap()}

#[test]
fn rfc9180_a1_base_mode(){
    let v=&vectors()["hpke_rfc9180_a1_base"];
    let (sk_e,pk_e)=hpke::derive_key_pair(&h(&v["ikmE"]));
    assert_eq!(pk_e.as_bytes().to_vec(),h(&v["pkEm"]));assert_eq!(sk_e.as_bytes().to_vec(),h(&v["skEm"]));
    let (sk_r,pk_r)=hpke::derive_key_pair(&h(&v["ikmR"]));
    assert_eq!(pk_r.as_bytes().to_vec(),h(&v["pkRm"]));assert_eq!(sk_r.as_bytes().to_vec(),h(&v["skRm"]));
    let info=h(&v["info"]);
    let (enc,ctx,shared)=hpke::setup_base_s_with(&pk_r,&info,&sk_e).unwrap();
    assert_eq!(enc.to_vec(),h(&v["enc"]));
    assert_eq!(shared.to_vec(),h(&v["shared_secret"]));
    assert_eq!(ctx.key.to_vec(),h(&v["key"]));assert_eq!(ctx.base_nonce.to_vec(),h(&v["base_nonce"]));
    assert_eq!(ctx.exporter_secret.to_vec(),h(&v["exporter_secret"]));
    let rx=hpke::setup_base_r(&enc,&sk_r,&info).unwrap();
    for e in v["encryptions"].as_array().unwrap(){
        let seq=e["seq"].as_u64().unwrap();
        assert_eq!(ctx.seal(seq,&h(&e["aad"]),&h(&e["pt"])),h(&e["ct"]),"seal seq {seq}");
        assert_eq!(rx.open(seq,&h(&e["aad"]),&h(&e["ct"])).unwrap(),h(&e["pt"]),"open seq {seq}");
    }
    for x in v["exports"].as_array().unwrap(){
        assert_eq!(ctx.export(&h(&x["context"]),x["length"].as_u64().unwrap() as usize).to_vec(),h(&x["value"]));
    }
}

#[test]
fn rfc8032_ed25519(){
    let v=&vectors()["ed25519_rfc8032_test1"];
    let mut bytes=vec![0u8;32];bytes.extend(h(&v["secret"]));
    let k=Keys::from_bytes(&bytes).unwrap();
    assert_eq!(k.public().ed25519.to_vec(),h(&v["public"]));
    assert_eq!(k.sign(&h(&v["message"])).to_vec(),h(&v["signature"]));
    let public:[u8;32]=h(&v["public"]).try_into().unwrap();
    assert!(verify(&public,&h(&v["message"]),&h(&v["signature"])).is_ok());
    assert!(verify(&public,b"x",&h(&v["signature"])).is_err());
}
