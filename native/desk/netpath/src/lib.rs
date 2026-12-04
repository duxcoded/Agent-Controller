//! R1d-3a transport for the str0m spike (Codex R1d-3 review: "a transport adapter, not just candidate gathering").
//!
//! - One UDP socket per usable local address (host candidates); VPN/tunnel interfaces are skipped by default.
//! - STUN Binding from each media socket to find its public mapping (server-reflexive candidates).
//! - `send` routes a str0m `Transmit` by its `source` address to the socket that owns it.
//! - `recv` waits on all sockets at once and reports which local address a datagram arrived on; replies to our
//!   own STUN transactions are consumed here and never reach str0m.
//!
//! TURN allocations (relayed candidates) come next and will plug in as another kind of "socket".

use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::time::{Duration, Instant};

use polling::{Event, Events, Poller};
use turn_client_proto::api::{TurnConfig, TurnEvent, TurnPollRet, TurnRecvRet};
use turn_client_proto::prelude::TurnClientApi;
use turn_client_proto::stun::agent::Transmit as StunTransmit;
use turn_client_proto::types::{Instant as TurnInstant, TransportType, TurnCredentials};
use turn_client_proto::udp::TurnClientUdp;

const MAGIC: u32 = 0x2112_A442;

static LOGGER: std::sync::OnceLock<fn(&str)> = std::sync::OnceLock::new();

/// Where netpath's diagnostics go (Android: logcat); default stderr.
pub fn set_logger(f: fn(&str)) { let _ = LOGGER.set(f); }

fn note(msg: &str) {
    match LOGGER.get() { Some(f) => f(msg), None => eprintln!("{msg}") }
}

/// Which local addresses get a media socket.
#[derive(Clone, Debug, Default)]
pub struct Filter {
    /// Also bind on VPN/tunnel interfaces (tun*, ppp*, wg*, utun*, "VPN" in the name).
    pub include_tunnels: bool,
    /// Also bind on IPv6 (global unicast only).
    pub ipv6: bool,
    /// Use only these addresses (e.g. the one LAN address of the spike so far).
    pub only: Vec<IpAddr>,
}

/// A local address worth offering as a host candidate.
pub fn usable_addresses(f: &Filter) -> io::Result<Vec<(String, IpAddr)>> {
    let mut out = Vec::new();
    for i in if_addrs::get_if_addrs()? {
        let ip = i.ip();
        if !f.only.is_empty() {
            if f.only.contains(&ip) { out.push((i.name.clone(), ip)); }
            continue;
        }
        if ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() { continue; }
        let name = i.name.to_ascii_lowercase();
        let tunnel = ["tun", "ppp", "wg", "utun", "ipsec"].iter().any(|p| name.starts_with(p)) || name.contains("vpn");
        if tunnel && !f.include_tunnels { continue; }
        match ip {
            IpAddr::V4(v4) => { if v4.is_link_local() { continue; } }
            IpAddr::V6(v6) => {
                if !f.ipv6 { continue; }
                let seg = v6.segments()[0];
                if seg & 0xffc0 == 0xfe80 || seg & 0xfe00 == 0xfc00 { continue; } // link-local, unique-local
            }
        }
        out.push((i.name.clone(), ip));
    }
    Ok(out)
}

struct Sock {
    s: UdpSocket,
    local: SocketAddr,
    name: String,
}

/// A STUN Binding we sent and have not seen answered.
struct Pending {
    sock: usize,
    server: SocketAddr,
    sent: Instant,
    tries: u32,
}

/// A TURN allocation used like one more socket: str0m sends from `relayed`, data from peers arrives "on" it.
/// The client is sans-IO (turn-client-proto); its datagrams go through `socks[sock]` to `server`.
struct Relay {
    client: TurnClientUdp,
    sock: usize,
    server: SocketAddr,
    relayed: Option<SocketAddr>,
    failed: bool,
}

pub struct Transport {
    /// Time base of the sans-IO TURN clients: `TurnInstant::from_std(epoch)` is the time since `epoch`.
    epoch: Instant,
    relays: Vec<Relay>,
    socks: Vec<Sock>,
    poller: Poller,
    events: Events,
    pending: HashMap<[u8; 12], Pending>,
    /// Finished transactions (with their server): duplicate answers to retransmissions are dropped here too,
    /// never handed to str0m (which rejects a STUN reply without integrity and ends the session).
    done: HashMap<[u8; 12], SocketAddr>,
    rng: u64,
    /// (local, remote) of the last datagram sent, to log path changes.
    last_path: Option<(SocketAddr, SocketAddr)>,
    last_peer_in: Option<SocketAddr>,
}

/// What `gather` found.
#[derive(Debug, Clone)]
pub struct Candidates {
    /// Local socket addresses (host candidates) with their interface names.
    pub host: Vec<(String, SocketAddr)>,
    /// (public mapping, base = the local socket address it belongs to, STUN server).
    pub srflx: Vec<(SocketAddr, SocketAddr, SocketAddr)>,
}

impl Transport {
    /// Binds one UDP socket (ephemeral port) per usable address.
    pub fn bind(f: &Filter) -> io::Result<Self> {
        let poller = Poller::new()?;
        let mut socks = Vec::new();
        for (name, ip) in usable_addresses(f)? {
            let s = match UdpSocket::bind(SocketAddr::new(ip, 0)) { Ok(s) => s, Err(_) => continue };
            s.set_nonblocking(true)?;
            let local = s.local_addr()?;
            // SAFETY: the socket stays in `socks` until Drop, where it is removed from the poller first.
            unsafe { poller.add(&s, Event::readable(socks.len()))?; }
            socks.push(Sock { s, local, name });
        }
        if socks.is_empty() { return Err(io::Error::new(io::ErrorKind::NotFound, "no usable local address")); }
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1);
        let seed = nanos ^ (std::process::id() as u64) << 32 ^ socks[0].local.port() as u64;
        Ok(Transport { epoch: Instant::now(), relays: Vec::new(), socks, poller, events: Events::new(), pending: HashMap::new(), done: HashMap::new(), rng: seed | 1, last_path: None, last_peer_in: None })
    }

    pub fn local_addrs(&self) -> Vec<(String, SocketAddr)> {
        self.socks.iter().map(|s| (s.name.clone(), s.local)).collect()
    }

    fn tid(&mut self) -> [u8; 12] {
        let mut t = [0u8; 12];
        for chunk in t.chunks_mut(4) {
            self.rng ^= self.rng << 13; self.rng ^= self.rng >> 7; self.rng ^= self.rng << 17;
            chunk.copy_from_slice(&(self.rng as u32).to_be_bytes());
        }
        t
    }

    fn send_binding(&mut self, sock: usize, server: SocketAddr, tries: u32) {
        let tid = self.tid();
        self.send_binding_tid(sock, server, tries, tid);
    }

    /// Retransmissions keep the transaction ID (RFC 8489 6.2.1): an answer to any copy completes it.
    fn send_binding_tid(&mut self, sock: usize, server: SocketAddr, tries: u32, tid: [u8; 12]) {
        if server.is_ipv4() != self.socks[sock].local.is_ipv4() { return; }
        let mut req = [0u8; 20];
        req[0..2].copy_from_slice(&0x0001u16.to_be_bytes());
        req[4..8].copy_from_slice(&MAGIC.to_be_bytes());
        req[8..20].copy_from_slice(&tid);
        if self.socks[sock].s.send_to(&req, server).is_ok() {
            self.pending.insert(tid, Pending { sock, server, sent: Instant::now(), tries });
        }
    }

    /// Host candidates plus server-reflexive ones from STUN `servers` ("host:port"), waiting at most `wait`.
    /// Bindings are retransmitted with the same transaction ID: 100, 200, 400 ms apart, at most 4 sends.
    pub fn gather(&mut self, servers: &[String], wait: Duration) -> Candidates {
        let addrs: Vec<SocketAddr> = servers.iter().filter_map(|s| s.to_socket_addrs().ok()).flatten().collect();
        for i in 0..self.socks.len() {
            for &a in &addrs { self.send_binding(i, a, 1); }
        }
        let mut srflx = Vec::new();
        let deadline = Instant::now() + wait;
        let mut buf = [0u8; 1500];
        while !self.pending.is_empty() {
            let now = Instant::now();
            if now >= deadline { break; }
            let retry: Vec<([u8; 12], usize, SocketAddr, u32)> = self.pending.iter()
                .filter(|(_, p)| p.tries < 4 && now.duration_since(p.sent) >= Duration::from_millis(100 << (p.tries - 1)))
                .map(|(t, p)| (*t, p.sock, p.server, p.tries)).collect();
            for (t, sock, server, tries) in retry { self.send_binding_tid(sock, server, tries + 1, t); }
            if self.pending.values().all(|p| p.tries >= 4 && now.duration_since(p.sent) >= Duration::from_millis(800)) { break; }
            let left = deadline.saturating_duration_since(Instant::now()).min(Duration::from_millis(20));
            if let Some(r) = self.recv_inner(&mut buf, left, Some(&mut srflx)) {
                // Anything else this early (a peer's ICE check) is dropped: str0m has no candidates yet.
                let _ = r;
            }
        }
        // Late answers are still recognised (and dropped) by `recv`, so keep the transaction IDs.
        srflx.sort(); srflx.dedup();
        Candidates { host: self.local_addrs(), srflx }
    }

    /// STUN and TURN at the same time (R1d-3b setup time): host candidates, server-reflexive ones from
    /// `servers`, and a relay on `turn` (server, user, pass). Returns as soon as one public address is
    /// known (both NATs are symmetric, so its IP is what a peer's TURN permission needs) and the
    /// allocation is done or failed, or at `wait`. Sockets that cannot reach the server (a VPN or WSL
    /// adapter) no longer hold everything up for the full wait.
    pub fn gather_with_turn(&mut self, servers: &[String], turn: Option<(&str, &str, &str)>, wait: Duration) -> (Candidates, Option<(SocketAddr, SocketAddr)>) {
        let addrs: Vec<SocketAddr> = servers.iter().filter_map(|s| s.to_socket_addrs().ok()).flatten().collect();
        for i in 0..self.socks.len() { for &a in &addrs { self.send_binding(i, a, 1); } }
        let relay = turn.and_then(|(server, user, pass)| {
            let addr = server.to_socket_addrs().ok()?.find(|a| self.socks.iter().any(|s| s.local.is_ipv4() == a.is_ipv4()))?;
            let sock = self.socks.iter().position(|s| s.local.is_ipv4() == addr.is_ipv4())?;
            let mut cfg = TurnConfig::new(TurnCredentials::new(user, pass));
            cfg.set_request_retransmits(Duration::from_millis(250), Duration::from_millis(1000), 6, Duration::from_millis(1500));
            let client = TurnClientUdp::allocate(self.socks[sock].local, addr, cfg);
            self.relays.push(Relay { client, sock, server: addr, relayed: None, failed: false });
            Some(self.relays.len() - 1)
        });
        let mut srflx = Vec::new();
        let deadline = Instant::now() + wait;
        let mut buf = [0u8; 1500];
        loop {
            let now = Instant::now();
            if now >= deadline { break; }
            let stun_done = self.pending.is_empty() || !srflx.is_empty()
                || self.pending.values().all(|p| p.tries >= 4 && now.duration_since(p.sent) >= Duration::from_millis(800));
            let turn_done = relay.is_none_or(|r| self.relays[r].relayed.is_some() || self.relays[r].failed);
            if stun_done && turn_done { break; }
            if !stun_done {
                let retry: Vec<([u8; 12], usize, SocketAddr, u32)> = self.pending.iter()
                    .filter(|(_, p)| p.tries < 4 && now.duration_since(p.sent) >= Duration::from_millis(100 << (p.tries - 1)))
                    .map(|(t, p)| (*t, p.sock, p.server, p.tries)).collect();
                for (t, sock, server, tries) in retry { self.send_binding_tid(sock, server, tries + 1, t); }
            }
            let left = self.service().min(deadline.saturating_duration_since(Instant::now())).min(Duration::from_millis(20));
            let _ = self.recv_inner(&mut buf, left, Some(&mut srflx));
        }
        srflx.sort(); srflx.dedup();
        let rel = relay.and_then(|r| self.relays[r].relayed.map(|a| (a, self.socks[self.relays[r].sock].local)));
        (Candidates { host: self.local_addrs(), srflx }, rel)
    }

    /// Allocates a UDP relay on the TURN `server` ("host:port") from the first socket of the server's address
    /// family. Returns (relayed address, local base) when the allocation succeeds within `wait`.
    pub fn allocate_turn(&mut self, server: &str, user: &str, pass: &str, wait: Duration) -> Option<(SocketAddr, SocketAddr)> {
        let addr = server.to_socket_addrs().ok()?.find(|a| self.socks.iter().any(|s| s.local.is_ipv4() == a.is_ipv4()))?;
        let sock = self.socks.iter().position(|s| s.local.is_ipv4() == addr.is_ipv4())?;
        let mut cfg = TurnConfig::new(TurnCredentials::new(user, pass));
        cfg.set_request_retransmits(Duration::from_millis(250), Duration::from_millis(1000), 6, Duration::from_millis(1500));
        let client = TurnClientUdp::allocate(self.socks[sock].local, addr, cfg);
        self.relays.push(Relay { client, sock, server: addr, relayed: None, failed: false });
        let r = self.relays.len() - 1;
        let deadline = Instant::now() + wait;
        let mut buf = [0u8; 1500];
        while Instant::now() < deadline && self.relays[r].relayed.is_none() && !self.relays[r].failed {
            let left = self.service().min(deadline.saturating_duration_since(Instant::now())).min(Duration::from_millis(20));
            let _ = self.recv_inner(&mut buf, left, None); // only TURN traffic is expected yet
        }
        let rel = &self.relays[r];
        rel.relayed.map(|a| (a, self.socks[rel.sock].local))
    }

    /// Drives every TURN client (refreshes, permissions, channel binds, retransmits); returns the next deadline.
    fn service(&mut self) -> Duration {
        let tnow = TurnInstant::from_std(self.epoch);
        let mut next = Duration::from_millis(50);
        for r in &mut self.relays {
            if r.failed { continue; }
            while let Some(t) = r.client.poll_transmit(tnow) {
                if std::env::var_os("NETPATH_DEBUG").is_some() { note(&format!("netpath debug: TURN send {} bytes", t.data.as_ref().len())); }
                let _ = self.socks[r.sock].s.send_to(t.data.as_ref(), t.to);
            }
            while let Some(ev) = r.client.poll_event() {
                match ev {
                    TurnEvent::AllocationCreated(_, a) => { note(&format!("netpath: TURN allocation {a} via {}", r.server)); r.relayed = Some(a); }
                    TurnEvent::AllocationCreateFailed(f) => { note(&format!("netpath: TURN allocation failed ({f:?}) via {}", r.server)); r.failed = true; }
                    TurnEvent::PermissionCreateFailed(_, ip) => note(&format!("netpath: TURN permission refused for {ip}")),
                    TurnEvent::PermissionCreated(_, ip) => note(&format!("netpath: TURN permission for {ip}")),
                    TurnEvent::ChannelCreated(_, a) => note(&format!("netpath: TURN channel for {a}")),
                    _ => {}
                }
            }
            let pr = r.client.poll(tnow);
            if std::env::var_os("NETPATH_DEBUG").is_some() { note(&format!("netpath debug: TURN poll {pr:?}")); }
            match pr {
                TurnPollRet::WaitUntil(t) => next = next.min(t.saturating_duration_since(tnow)),
                TurnPollRet::Closed => { note(&format!("netpath: TURN client closed")); r.failed = true; }
                _ => {}
            }
        }
        next
    }

    /// Relayed addresses with their local base sockets.
    /// The path media takes now, for the agent's session log: "relay" through our own TURN
    /// allocation or to the TURN server the peer is likely using (same host), "lan" to a private
    /// address, else "p2p".
    pub fn path_kind(&self, turn_host: Option<&str>) -> &'static str {
        let Some((source, destination)) = self.last_path else { return "unknown" };
        if self.relayed().iter().any(|(relayed, _)| *relayed == source) { return "relay"; }
        if turn_host.is_some_and(|h| h == destination.ip().to_string()) { return "relay"; }
        let private = match destination.ip() {
            IpAddr::V4(v) => v.is_private() || v.is_link_local() || v.is_loopback(),
            IpAddr::V6(v) => v.is_loopback() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80,
        };
        if private { "lan" } else { "p2p" }
    }
    pub fn relayed(&self) -> Vec<(SocketAddr, SocketAddr)> {
        self.relays.iter().filter_map(|r| r.relayed.map(|a| (a, self.socks[r.sock].local))).collect()
    }

    /// Sends a datagram from the socket bound to `source` (str0m's `Transmit.source`), or through the TURN
    /// allocation whose relayed address is `source` (permission and channel are created on first use).
    pub fn send(&mut self, source: SocketAddr, destination: SocketAddr, data: &[u8]) -> io::Result<()> {
        if let Some(i) = self.relays.iter().position(|r| r.relayed == Some(source)) {
            let tnow = TurnInstant::from_std(self.epoch);
            let r = &mut self.relays[i];
            if !r.client.have_permission(TransportType::Udp, destination.ip()) {
                let _ = r.client.create_permission(TransportType::Udp, destination.ip(), tnow);
                let _ = r.client.bind_channel(TransportType::Udp, destination, tnow);
            }
            if self.last_path != Some((source, destination)) {
                note(&format!("netpath: sending {source} (TURN via {}) -> {destination}", r.server));
                self.last_path = Some((source, destination));
            }
            let out = match r.client.send_to(TransportType::Udp, destination, data, tnow) {
                Ok(Some(t)) => Some(t.build()),
                Ok(None) => None,
                Err(_) => None, // no permission yet: ICE retransmits its checks
            };
            if let Some(t) = out { self.socks[r.sock].s.send_to(&t.data, t.to)?; }
            self.service();
            return Ok(());
        }
        let s = self.socks.iter().find(|s| s.local == source)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("no socket for {source}")))?;
        if self.last_path != Some((source, destination)) {
            note(&format!("netpath: sending {source} ({}) -> {destination}", s.name));
            self.last_path = Some((source, destination));
        }
        s.s.send_to(data, destination).map(|_| ())
    }

    /// Next datagram for str0m: (length, remote source, local destination). None on timeout.
    pub fn recv(&mut self, buf: &mut [u8], timeout: Duration) -> Option<(usize, SocketAddr, SocketAddr)> {
        let deadline = Instant::now() + timeout;
        loop {
            let mut left = deadline.saturating_duration_since(Instant::now());
            if !self.relays.is_empty() { left = left.min(self.service()); }
            match self.recv_inner(buf, left, None) {
                Some(r) => return Some(r),
                None if Instant::now() >= deadline => return None,
                None => continue,
            }
        }
    }

    /// One poll round. Our STUN responses are consumed (into `srflx` when given) and reported as None.
    fn recv_inner(&mut self, buf: &mut [u8], timeout: Duration, mut srflx: Option<&mut Vec<(SocketAddr, SocketAddr, SocketAddr)>>)
        -> Option<(usize, SocketAddr, SocketAddr)> {
        // Drain without waiting first: a ready socket must not wait for the poller.
        for _ in 0..2 {
            for i in 0..self.socks.len() {
                loop {
                    match self.socks[i].s.recv_from(buf) {
                        Ok((n, from)) => {
                            let local = self.socks[i].local;
                            if let Some(mapped) = self.own_stun_reply(&buf[..n], from) {
                                if let (Some(v), Some(m)) = (srflx.as_deref_mut(), mapped) { v.push((m, local, from)); }
                                continue;
                            }
                            // From a TURN server we use on this socket: control traffic, or data relayed from a peer.
                            if let Some(r) = self.relays.iter_mut().find(|r| r.sock == i && r.server == from) {
                                let t = StunTransmit { data: buf[..n].to_vec(), transport: TransportType::Udp, from, to: local };
                                let ret = r.client.recv(t, TurnInstant::from_std(self.epoch));
                                if std::env::var_os("NETPATH_DEBUG").is_some() { note(&format!("netpath debug: TURN recv {n} bytes -> {}", match &ret { TurnRecvRet::Handled => "handled", TurnRecvRet::Ignored(_) => "ignored", TurnRecvRet::PeerData(_) => "peer data", _ => "other" })); }
                                match ret {
                                    TurnRecvRet::PeerData(d) => {
                                        let (peer, relayed) = (d.peer, r.relayed);
                                        if self.last_peer_in != Some(peer) { note(&format!("netpath: relayed data from {peer}")); self.last_peer_in = Some(peer); }
                                        let data = d.data().to_vec();
                                        if let Some(rel) = relayed {
                                            let m = data.len().min(buf.len());
                                            buf[..m].copy_from_slice(&data[..m]);
                                            return Some((m, peer, rel));
                                        }
                                        continue;
                                    }
                                    TurnRecvRet::Ignored(_) => return Some((n, from, local)),
                                    _ => continue, // handled internally (responses, refreshes, ICMP)
                                }
                            }
                            return Some((n, from, local));
                        }
                        Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                        Err(_) => break, // e.g. ICMP port unreachable reported on Windows: ignore
                    }
                }
            }
            if timeout.is_zero() { return None; }
            self.events.clear();
            let _ = self.poller.wait(&mut self.events, Some(timeout));
            for ev in self.events.iter() {
                let _ = self.poller.modify(&self.socks[ev.key].s, Event::readable(ev.key));
            }
            if self.events.is_empty() { return None; }
        }
        None
    }

    /// If `p` answers one of our Binding requests (right transaction, from the server we asked): Some(mapping).
    fn own_stun_reply(&mut self, p: &[u8], from: SocketAddr) -> Option<Option<SocketAddr>> {
        if p.len() < 20 || p[0] & 0xc0 != 0 || u32::from_be_bytes([p[4], p[5], p[6], p[7]]) != MAGIC { return None; }
        let tid: [u8; 12] = p[8..20].try_into().ok()?;
        if self.done.get(&tid) == Some(&from) { return Some(None); }
        let pend = self.pending.get(&tid)?;
        if pend.server != from { return None; }
        self.pending.remove(&tid);
        if self.done.len() > 256 { self.done.clear(); }
        self.done.insert(tid, from);
        let class = u16::from_be_bytes([p[0], p[1]]);
        if class != 0x0101 { return Some(None); } // error response: consumed, no mapping
        Some(xor_mapped(p, &tid))
    }
}

impl Drop for Transport {
    fn drop(&mut self) {
        // Free TURN allocations on the server now instead of letting them hold the quota until they expire.
        let tnow = TurnInstant::from_std(self.epoch);
        for r in &mut self.relays {
            if r.relayed.is_none() { continue; }
            if r.client.delete(tnow).is_ok() {
                while let Some(t) = r.client.poll_transmit(tnow) { let _ = self.socks[r.sock].s.send_to(t.data.as_ref(), t.to); }
            }
        }
        for s in &self.socks { let _ = self.poller.delete(&s.s); }
    }
}

/// XOR-MAPPED-ADDRESS (0x0020) of a Binding success response.
fn xor_mapped(p: &[u8], tid: &[u8; 12]) -> Option<SocketAddr> {
    let len = u16::from_be_bytes([p[2], p[3]]) as usize;
    let end = (20 + len).min(p.len());
    let mut i = 20;
    while i + 4 <= end {
        let t = u16::from_be_bytes([p[i], p[i + 1]]);
        let l = u16::from_be_bytes([p[i + 2], p[i + 3]]) as usize;
        let v = p.get(i + 4..i + 4 + l)?;
        if t == 0x0020 && l >= 8 {
            let port = u16::from_be_bytes([v[2], v[3]]) ^ (MAGIC >> 16) as u16;
            match v[1] {
                1 => {
                    let a = u32::from_be_bytes([v[4], v[5], v[6], v[7]]) ^ MAGIC;
                    return Some(SocketAddr::new(IpAddr::from(a.to_be_bytes()), port));
                }
                2 if l >= 20 => {
                    let mut key = [0u8; 16];
                    key[..4].copy_from_slice(&MAGIC.to_be_bytes());
                    key[4..].copy_from_slice(tid);
                    let mut a = [0u8; 16];
                    for k in 0..16 { a[k] = v[4 + k] ^ key[k]; }
                    return Some(SocketAddr::new(IpAddr::from(a), port));
                }
                _ => return None,
            }
        }
        i += 4 + (l + 3) / 4 * 4;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xor_mapped_v4() {
        // RFC 5769 2.2 sample response (IPv4 192.0.2.1:32853), transaction b7 e7 a7 01 bc 34 d6 86 fa 87 df ae.
        let tid = [0xb7, 0xe7, 0xa7, 0x01, 0xbc, 0x34, 0xd6, 0x86, 0xfa, 0x87, 0xdf, 0xae];
        let mut p = vec![0x01, 0x01, 0x00, 0x0c, 0x21, 0x12, 0xa4, 0x42];
        p.extend_from_slice(&tid);
        p.extend_from_slice(&[0x00, 0x20, 0x00, 0x08, 0x00, 0x01, 0xa1, 0x47, 0xe1, 0x12, 0xa6, 0x43]);
        assert_eq!(xor_mapped(&p, &tid), Some("192.0.2.1:32853".parse().unwrap()));
    }

    #[test]
    fn stun_against_itself_is_not_ours_without_transaction() {
        let mut t = Transport::bind(&Filter { only: vec!["127.0.0.1".parse().unwrap()], ..Default::default() }).unwrap();
        let p = [0x01, 0x01, 0, 0, 0x21, 0x12, 0xa4, 0x42, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        assert!(t.own_stun_reply(&p, "127.0.0.1:9".parse().unwrap()).is_none());
    }

    #[test]
    fn routes_by_source_and_reports_destination() {
        let only = Filter { only: vec!["127.0.0.1".parse().unwrap()], ..Default::default() };
        let mut a = Transport::bind(&only).unwrap();
        let mut b = Transport::bind(&only).unwrap();
        let (_, la) = a.local_addrs()[0].clone();
        let (_, lb) = b.local_addrs()[0].clone();
        a.send(la, lb, b"hello").unwrap();
        let mut buf = [0u8; 64];
        let (n, from, to) = b.recv(&mut buf, Duration::from_secs(1)).expect("datagram");
        assert_eq!((&buf[..n], from, to), (&b"hello"[..], la, lb));
        assert!(b.recv(&mut buf, Duration::from_millis(30)).is_none());
    }
}
