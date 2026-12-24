//! Human operations on a real terminal. Values must appear only on
//! the terminal, never in a reply frame, client output, or the audit log.

use super::daemon_harness::human_daemon;
use super::meta::SecretMeta;
use super::operation::{DescriptorProblem, Operation, Outcome, Refusal, SecretSelector};
use super::operation::{ValueChange, ValueSource};
use super::pty_harness::{Fd, Session, Step};
use super::run_harness::tempdir;
use super::FakeBackend;
use base64::Engine;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

pub(super) const VALUE: &str = "FAKE-human-value-0003";

pub(super) fn vault() -> Arc<FakeBackend> {
    let entry = |id: &str, key: &str, value: &str| {
        let meta = SecretMeta {
            id: id.into(),
            key: key.into(),
            project: Some("Test".into()),
            project_id: Some("p1".into()),
            note: String::new(),
        };
        (id.to_string(), (meta, value.to_string()))
    };
    Arc::new(FakeBackend::new(HashMap::from([
        entry("s1", "TOKEN", VALUE),
        entry("s2", "OTHER", "FAKE-other-value-0005"),
    ])))
}

pub(super) fn key(key: &str) -> SecretSelector {
    SecretSelector::Key {
        key: key.into(),
        project: None,
    }
}

fn tty(op: Operation) -> Step {
    Step {
        op,
        fds: vec![Fd::Tty],
    }
}

#[test]
fn reveal_writes_the_value_only_to_the_terminal() {
    let dir = tempdir("human-reveal");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let mut session = Session::start(
        &socket,
        vec![tty(Operation::Reveal {
            secret: key("TOKEN"),
        })],
    );
    assert!(
        session.wait_for(VALUE, 1),
        "value never reached the terminal"
    );
    session.expect("press Enter", 1);
    session.type_keys("\r");
    let done = session.finish();
    daemon.join().unwrap();
    let reply = serde_json::to_string(&done.results).unwrap();
    assert_eq!(
        done.results[0].reply,
        Ok(Outcome::Revealed {
            key: "TOKEN".into()
        })
    );
    assert!(!reply.contains(VALUE), "reply frame leaked the value");
    assert!(!done.stdout.contains(VALUE) && !done.stderr.contains(VALUE));
    let audit = std::fs::read_to_string(dir.join("audit.log")).unwrap();
    assert!(
        audit.contains("op=reveal") && audit.contains("key=TOKEN"),
        "{audit}"
    );
    assert!(!audit.contains(VALUE));
    assert_eq!(vault.fetch_count(), 1);
}

fn replace_token() -> Step {
    tty(Operation::Edit {
        secret: key("TOKEN"),
        new_key: None,
        note: None,
        value: ValueChange::Replace(ValueSource::TtyPrompt),
    })
}

#[test]
fn cancelling_the_value_prompt_writes_nothing() {
    let dir = tempdir("human-cancel");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let mut session = Session::start(&socket, vec![replace_token()]);
    session.expect("New value for TOKEN", 1);
    session.type_keys("\x03");
    let done = session.finish();
    daemon.join().unwrap();
    assert_eq!(done.results[0].reply, Err(Refusal::Cancelled));
    assert_eq!(vault.write_count(), 0);
}

#[test]
fn a_disconnect_during_the_value_prompt_writes_nothing() {
    let dir = tempdir("human-disconnect");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let mut session = Session::start(&socket, vec![replace_token()]);
    session.expect("New value for TOKEN", 1);
    session.kill();
    daemon.join().unwrap();
    session.finish();
    assert_eq!(vault.write_count(), 0);
}

/// The value is never read from the vault, so none can be disclosed.
#[test]
fn a_reveal_whose_client_leaves_during_the_lookup_fetches_nothing() {
    let dir = tempdir("reveal-leave");
    let slow = Arc::into_inner(vault()).unwrap();
    let vault = Arc::new(slow.with_catalog_delay(Duration::from_millis(500)));
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let reveal = tty(Operation::Reveal {
        secret: key("TOKEN"),
    });
    let mut session = Session::start(&socket, vec![reveal]);
    let deadline = Instant::now() + Duration::from_secs(10);
    while vault.catalog_count() == 0 {
        assert!(Instant::now() < deadline, "the lookup never started");
        std::thread::sleep(Duration::from_millis(5));
    }
    session.kill();
    daemon.join().unwrap();
    session.finish();
    assert_eq!(vault.fetch_count(), 0);
}

#[test]
fn copy_edit_and_delete_run_without_any_input() {
    let dir = tempdir("human-fresh");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let steps = vec![
        tty(Operation::Copy {
            secret: key("TOKEN"),
        }),
        tty(Operation::Edit {
            secret: key("TOKEN"),
            new_key: None,
            note: Some("rotated".into()),
            value: ValueChange::Keep,
        }),
        tty(Operation::Delete {
            secret: key("OTHER"),
        }),
    ];
    let done = Session::start(&socket, steps).finish();
    daemon.join().unwrap();
    let encoded = base64::engine::general_purpose::STANDARD.encode(VALUE);
    assert!(done.screen.contains(&format!("\x1b]52;c;{encoded}\x07")));
    let replies: Vec<_> = done.results.into_iter().map(|r| r.reply).collect();
    assert_eq!(
        replies[0],
        Ok(Outcome::CopySent {
            key: "TOKEN".into()
        })
    );
    let Ok(Outcome::Edited { meta }) = &replies[1] else {
        panic!("edit failed: {replies:?}");
    };
    assert_eq!(
        (meta.key.as_str(), meta.note.as_str()),
        ("TOKEN", "rotated")
    );
    assert_eq!(
        replies[2],
        Ok(Outcome::Deleted {
            id: "s2".into(),
            key: "OTHER".into()
        })
    );
    assert_eq!(
        vault.stored("s1").unwrap(),
        VALUE.as_bytes(),
        "metadata edit kept the value"
    );
    assert_eq!(vault.stored("s2"), None);
}

#[test]
fn a_replacement_value_is_read_from_the_terminal() {
    let dir = tempdir("human-replace");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let mut session = Session::start(&socket, vec![replace_token()]);
    session.expect("New value for TOKEN", 1);
    session.type_keys("FAKE-new-value-0004\r");
    let done = session.finish();
    daemon.join().unwrap();
    assert!(matches!(done.results[0].reply, Ok(Outcome::Edited { .. })));
    assert_eq!(vault.stored("s1").unwrap(), b"FAKE-new-value-0004");
    assert!(
        !done.screen.contains("FAKE-new-value-0004"),
        "value was echoed"
    );
}

#[test]
fn bad_descriptors_are_refused_before_any_fetch() {
    let dir = tempdir("human-descriptors");
    let vault = vault();
    let (socket, daemon) = human_daemon(&dir, vault.clone(), 1);
    let reveal = |fds: Vec<Fd>| Step {
        op: Operation::Reveal {
            secret: key("TOKEN"),
        },
        fds,
    };
    let steps = vec![
        reveal(vec![Fd::Pipe("x".into())]),
        reveal(vec![Fd::DevNull]),
        reveal(vec![Fd::ForeignPty]),
        reveal(vec![]),
        reveal(vec![Fd::Tty, Fd::PipeWriter]),
    ];
    let done = Session::start(&socket, steps).finish();
    daemon.join().unwrap();
    let problem = |problem| Err(Refusal::Descriptors { problem });
    let replies: Vec<_> = done.results.iter().map(|r| r.reply.clone()).collect();
    assert_eq!(
        replies,
        [
            problem(DescriptorProblem::NotATerminal),
            problem(DescriptorProblem::NotATerminal),
            problem(DescriptorProblem::NotControlling),
            problem(DescriptorProblem::WrongCount {
                expected: 1,
                received: 0
            }),
            problem(DescriptorProblem::WrongCount {
                expected: 1,
                received: 2
            }),
        ]
    );
    assert_eq!(
        done.results[4].writer_closed,
        Some(true),
        "extra descriptor stayed open"
    );
    assert_eq!(vault.fetch_count(), 0);
}
