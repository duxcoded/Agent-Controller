//! Test helper for tests/job.rs: start `ping`, bind it to the agent job, then exit abruptly
//! (no destructors), like a hard kill of the agent. Prints the child pid first.
#[tokio::main]
async fn main(){
    let child=tokio::process::Command::new("ping").args(["-n","60","127.0.0.1"]).stdout(std::process::Stdio::null()).spawn().unwrap();
    pygg_sync_agent::control::bind_to_agent(&child);
    println!("{}",child.id().unwrap());
    std::process::exit(0);
}
