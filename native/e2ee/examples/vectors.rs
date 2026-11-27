//! Prints Pygg Sync's own deterministic vectors (frame, pair MAC, box, pad, fingerprint, sealed
//! wrap) as JSON, for tests/fixtures/e2ee-vectors.json. Run: cargo run -p pygg-sync-e2ee --example vectors
use pygg_sync_e2ee::*;
fn hx(b:&[u8])->String{b.iter().map(|x|format!("{x:02x}")).collect()}
fn main(){
    let frame_v=frame("pygg-sync cmd-sig v1",&[b"5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f",b"",&[0xff,0x00]]);
    let secret=[7u8;32];let transcript=frame("pygg-sync pair v1",&[b"device",b"pc-x",b"pc-ed",b"phone-x",b"phone-ed"]);
    let key=[9u8;16];let aad=frame("pygg-sync hb v1",&[b"device",&3u64.to_be_bytes(),&42u64.to_be_bytes()]);
    let bx=seal_box(&key,3,42,&aad,b"{\"project\":\"site\"}");
    let keys=Keys::from_bytes(&[[1u8;32],[2u8;32]].concat()).unwrap();let p=keys.public();
    let (sk_e,_)=hpke::derive_key_pair(b"pygg-sync vector ephemeral");
    let (_,pk_r)=hpke::derive_key_pair(b"pygg-sync vector recipient");
    let info=frame("pygg-sync wrap v1",&[b"device",&3u64.to_be_bytes(),b"viewer"]);
    let (enc,ctx,_)=hpke::setup_base_s_with(&pk_r,&info,&sk_e).unwrap();
    let wrapped=[enc.as_slice(),&ctx.seal(0,b"",&key)].concat();
    let v=serde_json::json!({
        "frame":{"label":"pygg-sync cmd-sig v1","fields_hex":[hx(b"5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f"),"","ff00"],"out":hx(&frame_v)},
        "pair_mac":{"secret":hx(&secret),"transcript":hx(&transcript),"mac":hx(&pair_mac(&secret,&transcript))},
        "box":{"key":hx(&key),"epoch":3,"seq":42,"aad":hx(&aad),"pt":hx(b"{\"project\":\"site\"}"),"ct":hx(&bx)},
        "pad":{"in":"616263","bucket":8,"out":hx(&pad(b"abc",8))},
        "keys":{"secret":hx(&keys.to_bytes()[..]),"x25519":hx(&p.x25519),"ed25519":hx(&p.ed25519),"fingerprint":fingerprint(&p)},
        "wrap":{"ikmE":hx(b"pygg-sync vector ephemeral"),"ikmR":hx(b"pygg-sync vector recipient"),"info":hx(&info),"content_key":hx(&key),"sealed":hx(&wrapped)}
    });
    println!("{}",serde_json::to_string_pretty(&v).unwrap());
}
