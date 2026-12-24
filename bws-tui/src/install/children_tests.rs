use super::busy;

#[test]
fn busy_lists_the_direct_program_and_pid_without_arguments_or_environment() {
    let mut child = std::process::Command::new("/bin/sh")
        .args(["-c", "read line", "private-argument"])
        .env("TEST_VALUE", "private-value")
        .stdin(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let message = busy(std::process::id() as i32);
    let pid = child.id();
    drop(child.stdin.take());
    child.wait().unwrap();
    assert!(message.contains(&format!("sh (pid {pid})")), "{message}");
    assert!(!message.contains("private-"));
    assert!(message.contains("maintenance"));
}
