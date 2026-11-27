mod common;
#[cfg(windows)]
#[test]
fn managed_runs_die_with_the_agent_even_on_a_hard_exit(){
    let exe=common::example("job_probe");
    if !exe.is_file(){panic!("build examples first: {}",exe.display());}
    let out=std::process::Command::new(&exe).output().unwrap();
    let pid:u32=String::from_utf8_lossy(&out.stdout).trim().parse().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(800));
    let list=std::process::Command::new("tasklist").args(["/FI",&format!("PID eq {pid}"),"/NH"]).output().unwrap();
    assert!(!String::from_utf8_lossy(&list.stdout).to_ascii_lowercase().contains("ping"),"child outlived the agent");
}
