//! A test daemon. Sockets, descriptors, and terminals are real.

use super::human::HumanConfig;
use super::{audit, daemon, FakeBackend};
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// A daemon that serves `connections` connections, each on its own thread.
pub(super) fn human_daemon(
    dir: &Path,
    backend: Arc<FakeBackend>,
    connections: usize,
) -> (PathBuf, std::thread::JoinHandle<()>) {
    let socket = dir.join("hush.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let audit = Arc::new(audit::FileAuditLog::open(&dir.join("audit.log")).unwrap());
    let human = Arc::new(HumanConfig::default());
    let handle = std::thread::spawn(move || {
        let workers: Vec<_> = (0..connections)
            .map(|_| {
                let (stream, _) = listener.accept().unwrap();
                let (backend, audit, human) = (backend.clone(), audit.clone(), human.clone());
                std::thread::spawn(move || {
                    let run = super::run_prepare::RunConfig::default();
                    let _ = daemon::serve_connection_with(stream, &*backend, &*audit, &run, &human);
                })
            })
            .collect();
        for worker in workers {
            worker.join().unwrap();
        }
    });
    (socket, handle)
}
