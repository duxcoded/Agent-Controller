//! Asks the installed unlock service for a challenge (and signs nothing): checks the pipe works.
fn main() {
    #[cfg(windows)]
    match desk_secure::client::challenge() {
        Ok(p) => println!("challenge ok: session {} expires in {} ms", p.challenge.session, p.challenge.expires_ms - desk_secure::now_ms()),
        Err(r) => println!("refused: reason {r}"),
    }
}
