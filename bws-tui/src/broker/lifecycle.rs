//! Only a daemon holding the owner lock may publish a socket. The activity
//! lock is separate so updates can stop admissions while probing health.
use super::{protocol::ResponseFrame, server};
use anyhow::{ensure, Context, Result};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

static ACTIVITY: OnceLock<PathBuf> = OnceLock::new();
static IMAGE: OnceLock<(u64, u64)> = OnceLock::new();

pub(crate) fn version() -> Result<ResponseFrame> {
    let &(device, inode) = IMAGE.get().context("daemon has no image identity")?;
    let gate = fs::metadata(ACTIVITY.get().context("missing activity lock")?)?;
    Ok(ResponseFrame::Version {
        activity: (gate.dev(), gate.ino()),
        version: env!("CARGO_PKG_VERSION").into(),
        device,
        inode,
    })
}

fn guard_file(path: &Path, create: bool) -> Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(create)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let m = file.metadata()?;
    // SAFETY: geteuid has no preconditions.
    ensure!(
        m.is_file()
            && m.uid() == unsafe { libc::geteuid() }
            && m.nlink() == 1
            && m.mode() & 0o077 == 0,
        "unsafe daemon lock"
    );
    Ok(file)
}

pub(crate) fn admit() -> Result<Option<File>> {
    let Some(path) = ACTIVITY.get() else {
        return Ok(None);
    }; // in-process tests
    let file = guard_file(path, false)?;
    file.try_lock_shared()?;
    Ok(Some(file))
}

pub(crate) fn pause(path: &Path) -> Result<File> {
    let file = guard_file(path, false)?;
    file.try_lock().context("a hush run or another operation is active. Wait for it to finish before updating. Nothing stopped")?;
    Ok(file)
}

pub(crate) fn start(socket: &Path, audit: &Path) -> Result<(UnixListener, File)> {
    let m = fs::metadata(std::env::current_exe()?)?;
    IMAGE.set((m.dev(), m.ino())).expect("only one daemon");
    let pair = bind(socket)?;
    let path = if cfg!(target_os = "macos") {
        audit.with_file_name("hush.activity")
    } else {
        socket.with_extension("activity")
    };
    guard_file(&path, true)?;
    ACTIVITY.set(path).expect("only one daemon");
    Ok(pair)
}

fn bind(socket: &Path) -> Result<(UnixListener, File)> {
    server::prepare_socket_dir(socket.parent().context("socket needs a parent")?)?;
    let lease = guard_file(&socket.with_extension("owner"), true)?;
    lease.try_lock().context("another daemon owns the socket")?;
    // A refused Darwin connect alone is ambiguous. Only reclaim our own
    // recorded socket after acquiring the lease left by the dead process.
    if let Ok(m) = fs::symlink_metadata(socket) {
        let mut recorded = String::new();
        (&lease).take(128).read_to_string(&mut recorded)?;
        if m.file_type().is_socket()
            && recorded == identity(&m)
            && matches!(super::server::socket_has_liveness(socket), Err(e) if e.downcast_ref::<std::io::Error>().is_some_and(|io| io.kind() == std::io::ErrorKind::ConnectionRefused))
        {
            fs::remove_file(socket)?;
        }
    }
    let listener = bind_and_record(socket, &lease)?;
    Ok((listener, lease))
}

fn bind_and_record(socket: &Path, mut lease: &File) -> Result<UnixListener> {
    let listener = server::bind_listener(socket)?;
    // We still hold the owner lease and the socket directory is private to
    // the daemon owner. Never leave a socket a later start cannot identify.
    let mut record = || -> std::io::Result<()> {
        let id = identity(&fs::symlink_metadata(socket)?);
        lease.set_len(0)?;
        lease.rewind()?;
        lease.write_all(id.as_bytes())
    };
    if let Err(error) = record() {
        fs::remove_file(socket).context("cannot clean up unrecorded daemon socket")?;
        return Err(error).context("cannot record daemon socket identity");
    }
    Ok(listener)
}

fn identity(m: &fs::Metadata) -> String {
    format!("{}:{}:{}:{}", m.dev(), m.ino(), m.ctime(), m.ctime_nsec())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::broker::private_temp_harness::PrivateTemp;

    #[test]
    fn failed_owner_record_does_not_strand_the_next_start() {
        let root = PrivateTemp::new("record");
        let socket = root.path().join("h.sock");
        let owner = socket.with_extension("owner");
        drop(guard_file(&owner, true).unwrap());
        let lease = File::open(&owner).unwrap();
        lease.try_lock().unwrap();
        let error = bind_and_record(&socket, &lease).unwrap_err();
        assert!(error.to_string().contains("record daemon socket identity"));
        assert!(!socket.exists());
        drop(lease);
        drop(bind(&socket).unwrap());
    }

    #[test]
    fn update_and_runs_exclude_each_other_in_both_directions() {
        let root = PrivateTemp::new("gate");
        let path = root.path().join("activity");
        let run = guard_file(&path, true).unwrap();
        run.try_lock_shared().unwrap();
        assert!(pause(&path).is_err());
        drop(run);
        let update = pause(&path).unwrap();
        let next = guard_file(&path, false).unwrap();
        assert!(next.try_lock_shared().is_err());
        drop(update);
        next.try_lock_shared().unwrap();
    }

    #[test]
    fn dead_owner_allows_rebind_but_live_or_foreign_owner_does_not() {
        let root = PrivateTemp::new("lease");
        let path = root.path().join("h.sock");
        let first = bind(&path).unwrap();
        assert!(bind(&path).is_err());
        drop(first);
        let second = bind(&path).unwrap();
        drop(second);
        // A rollback and the next upgrade both have to recover a stale socket.
        drop(bind(&path).unwrap());
        fs::remove_file(&path).unwrap();
        let foreign = UnixListener::bind(&path).unwrap();
        assert!(bind(&path).is_err());
        assert!(path.exists());
        drop(foreign);
    }
}
