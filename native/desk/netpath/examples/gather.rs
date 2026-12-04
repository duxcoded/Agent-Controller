//! cargo run -p netpath --example gather [stun host:port ...]  -> host and server-reflexive candidates.
//! With DESK_TURN=host:port DESK_TURN_USER=.. DESK_TURN_PASS=.. also allocates a TURN relay.
fn main() {
    let mut servers: Vec<String> = std::env::args().skip(1).collect();
    if servers.is_empty() { servers.push("stun.l.google.com:19302".into()); }
    let mut t = netpath::Transport::bind(&netpath::Filter::default()).expect("bind");
    let c = t.gather(&servers, std::time::Duration::from_millis(600));
    for (n, a) in &c.host { println!("host  {a}  ({n})"); }
    for (m, base, server) in &c.srflx { println!("srflx {m}  base {base}  via {server}"); }
    if let (Ok(s), Ok(u), Ok(p)) = (std::env::var("DESK_TURN"), std::env::var("DESK_TURN_USER"), std::env::var("DESK_TURN_PASS")) {
        let t0 = std::time::Instant::now();
        match t.allocate_turn(&s, &u, &p, std::time::Duration::from_secs(3)) {
            Some((relayed, base)) => println!("relay {relayed}  base {base}  in {} ms", t0.elapsed().as_millis()),
            None => println!("relay: allocation failed"),
        }
    }
}
