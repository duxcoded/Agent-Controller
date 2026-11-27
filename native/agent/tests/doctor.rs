use std::{io::{Read,Write},net::TcpListener,sync::{Arc,Mutex}};

/// A one-request local collector that records the Authorization header it received.
fn fake_collector(body:&'static str)->(u16,Arc<Mutex<Vec<String>>>){
    let listener=TcpListener::bind("127.0.0.1:0").unwrap();
    let port=listener.local_addr().unwrap().port();
    let seen=Arc::new(Mutex::new(vec![]));let log=seen.clone();
    std::thread::spawn(move||{
        for mut stream in listener.incoming().flatten().take(1){
            let mut buf=[0u8;4096];let n=stream.read(&mut buf).unwrap_or(0);
            let req=String::from_utf8_lossy(&buf[..n]).to_string();
            if let Some(line)=req.lines().find(|l|l.to_ascii_lowercase().starts_with("authorization:")){log.lock().unwrap().push(line.to_string());}
            let _=write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",body.len(),body);
        }
    });
    (port,seen)
}

#[tokio::test]
async fn doctor_sends_the_collector_token_only_locally_and_never_prints_it(){
    let secret="s3cret-".repeat(5);
    let (port,seen)=fake_collector(r#"{"mode":"development","collector":"enabled","sessions":2,"observed":1,"runtime":"rust","snapshots":[]}"#);
    // A plain-http non-local relay is refused, not contacted.
    let report=pygg_sync_agent::doctor::run_with(Some("http://example.com".into()),Some(secret.clone()),Some(port)).await;
    assert_eq!(report["collector"]["status"],"reachable");
    assert_eq!(report["collector"]["observed"],1);
    assert_ne!(report["relay"]["status"],"reachable");
    assert_eq!(seen.lock().unwrap().as_slice(),[format!("authorization: Bearer {secret}")]);
    assert!(!report.to_string().contains(&secret),"token never in the report");
}
