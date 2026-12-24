//! The remembered password on real terminals: same window yes, other window no.

use super::daemon_harness::{human_daemon, FakeAuth, PASSWORD};
use super::human_tests::{key, tty, vault};
use super::operation::{Operation, Refusal};
use super::pty_harness::Session;
use super::run_harness::tempdir;

#[test]
fn one_password_covers_the_next_copies_and_reveals_on_that_terminal() {
    let dir = tempdir("human-remember");
    let (vault, auth) = (vault(), FakeAuth::new());
    let (socket, daemon) = human_daemon(&dir, vault.clone(), auth.clone(), 1);
    let copy = |name: &str| tty(Operation::Copy { secret: key(name) });
    let steps = vec![
        copy("TOKEN"),
        copy("OTHER"),
        tty(Operation::Reveal {
            secret: key("TOKEN"),
        }),
    ];
    let mut session = Session::start(&socket, steps);
    session.expect("Password for", 1);
    session.type_keys(&format!("{PASSWORD}\r"));
    session.expect("press Enter", 1);
    session.type_keys("\r");
    let done = session.finish();
    daemon.join().unwrap();
    assert!(done.results.iter().all(|result| result.reply.is_ok()));
    assert_eq!(done.screen.matches("Password for").count(), 1);
    assert_eq!((auth.calls(), vault.fetch_count()), (1, 3));
    let audit = std::fs::read_to_string(dir.join("audit.log")).unwrap();
    assert_eq!(audit.matches("op=copy").count(), 2, "{audit}");
    assert_eq!(audit.matches("op=reveal").count(), 1, "{audit}");
}

#[test]
fn another_terminal_window_must_ask_for_itself() {
    let dir = tempdir("human-other-window");
    let (vault, auth) = (vault(), FakeAuth::new());
    let (socket, daemon) = human_daemon(&dir, vault.clone(), auth.clone(), 2);
    let copy = || {
        vec![tty(Operation::Copy {
            secret: key("TOKEN"),
        })]
    };
    let mut first = Session::start(&socket, copy());
    first.expect("Password for", 1);
    first.type_keys(&format!("{PASSWORD}\r"));
    assert!(first.finish().results[0].reply.is_ok());
    let mut second = Session::start(&socket, copy());
    second.expect("Password for", 1);
    second.type_keys("\x03");
    let done = second.finish();
    daemon.join().unwrap();
    assert_eq!(done.results[0].reply, Err(Refusal::ApprovalCancelled));
    assert_eq!((auth.calls(), vault.fetch_count()), (1, 1));
}
