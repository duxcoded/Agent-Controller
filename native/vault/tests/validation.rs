use pygg_sync_vault::valid_token;
#[test]
fn only_fixed_hex_tokens(){
    assert!(valid_token(&"a".repeat(64)));
    assert!(!valid_token(&"A".repeat(64)));
    assert!(!valid_token(&"a".repeat(63)));
}
