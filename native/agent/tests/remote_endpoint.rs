use pygg_sync_agent::relay;
#[test]
fn remote_https_origin_only(){
    assert!(relay::remote_endpoint("https://sync.example.com").is_ok());
    for bad in ["http://sync.example.com","https://a:b@sync.example.com","https://sync.example.com/path","https://sync.example.com/?x=1","https://sync.example.com/#fragment"]{assert!(relay::remote_endpoint(bad).is_err());}
    assert!(relay::endpoint("https://sync.example.com").is_err());
}
