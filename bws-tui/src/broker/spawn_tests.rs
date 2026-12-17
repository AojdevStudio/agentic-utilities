//! macOS charges a process's privacy decisions, such as Local Network, to its
//! responsible process. A `hush run` child must answer for itself, not for the
//! root daemon that started it (#136).

use super::spawn::{spawn, ChildPlan};

extern "C" {
    fn responsibility_get_pid_responsible_for_pid(pid: libc::pid_t) -> libc::pid_t;
}

#[test]
fn a_run_child_is_its_own_responsible_process() {
    let plan = ChildPlan {
        programs: vec![c"/bin/cat".into()],
        argv: vec![c"cat".into()],
        envp: Vec::new(),
        cwd: c"/".into(),
        identity: None,
        delivery_fds: 0,
    };
    let child = spawn(&plan).unwrap();
    // `spawn` returns once the error pipe closes on exec, so `cat` is running.
    // SAFETY: reads the kernel's record for our own live child.
    let responsible = unsafe { responsibility_get_pid_responsible_for_pid(child.pid) };
    drop(child.stdin);
    let mut status = 0;
    // SAFETY: pid is our own child; waitpid reaps it once end of input stops `cat`.
    unsafe { libc::waitpid(child.pid, &mut status, 0) };
    assert_eq!(
        responsible, child.pid,
        "the child answers to pid {responsible}, not itself"
    );
}
