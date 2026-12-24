//! In-place updates of an existing, healthy, managed installation.
use super::{
    custody::{Dir, Owner, Walk},
    layout::{rel, LAUNCHD_LABEL, UNIT_NAME},
    native_host, native_io, release, sys, version, Fact,
};
use crate::broker::lifecycle;
use anyhow::{bail, ensure, Context, Result};
use semver::Version;
use std::{
    fs::{self, File, Permissions},
    io::Write,
    os::{
        fd::AsRawFd,
        unix::fs::{MetadataExt, PermissionsExt},
    },
    path::Path,
    time::{Duration, Instant},
};

const BINARY: &str = "/usr/local/bin/hush";
const SOCKET: &str = if cfg!(target_os = "macos") {
    "/private/var/run/hush/hush.sock"
} else {
    "/run/hush/hush.sock"
};
// Darwin's /var/run is group writable. Only use it for peer-authenticated
// socket connections. Keep the admission lock in the private audit directory.
const ACTIVITY: &str = if cfg!(target_os = "macos") {
    "/private/var/db/hush/hush.activity"
} else {
    "/run/hush/hush.activity"
};
const STAGE: &str = ".hush-update";
const ROOT: Owner = Owner(0);

fn checked<T>(fact: Fact<T>) -> Result<T> {
    match fact {
        Fact::Known(t) => Ok(t),
        Fact::Unknown(why) | Fact::Refused(why) => bail!("{why}"),
    }
}

fn directory(root: &Dir, path: &Path) -> Result<Dir> {
    let Walk::Found(dir) = checked(root.walk(rel(path), ROOT))? else {
        bail!("missing {}", path.display())
    };
    Ok(dir)
}

pub(crate) fn run() -> Result<()> {
    let root = checked(Dir::open_root(Path::new("/"), ROOT))?;
    let binary = Path::new(BINARY);
    checked(root.executable(rel(binary), ROOT))?;
    ensure!(
        std::env::current_exe()? == binary,
        "run the installed {BINARY} update"
    );
    // SAFETY: geteuid takes no arguments. Only the fixed, checked binary
    // may be elevated. Never forward arguments, PATH, or a user URL.
    if unsafe { libc::geteuid() } != 0 {
        return Err(native_host::elevate_update(BINARY).into());
    }
    let current = Version::parse(env!("CARGO_PKG_VERSION"))?;
    let activity = Path::new(ACTIVITY);
    directory(&root, activity.parent().unwrap())?;
    let bin = directory(&root, binary.parent().unwrap())?;
    let pid = health(&current).context("update needs a matching broker. Drain active jobs and restart the managed service first (see docs/updates.md)")?;
    let Some(release) = release::download(&root, &current)? else {
        println!("Hush {current} is already current. The daemon matches.");
        return Ok(());
    };
    let Some(_pause) = lifecycle::pause(activity)? else {
        bail!("{}", super::children::busy(pid));
    };
    // Recheck after the download and after acquiring exclusive admission.
    checked(root.executable(rel(binary), ROOT))?;
    health(&current)?;
    println!(
        "Updating Hush {current} to {}. Restarting the daemon.",
        release.version
    );
    // Block ordinary termination for staging, the swap and recovery window. This
    // command exits immediately afterwards. SIGKILL/power loss need recovery.
    unsafe {
        let mut mask = std::mem::zeroed();
        libc::sigemptyset(&mut mask);
        for sig in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP, libc::SIGQUIT] {
            libc::sigaddset(&mut mask, sig);
        }
        sys::check(libc::sigprocmask(
            libc::SIG_BLOCK,
            &mask,
            std::ptr::null_mut(),
        ))?;
    }
    let stage = binary.with_file_name(STAGE);
    let mut file =
        File::from(sys::create_exclusive(bin.fd(), STAGE).context(
            "cannot create update file. Check for an interrupted update before retrying",
        )?);
    let staged = (|| -> Result<()> {
        file.write_all(&release.bytes)?;
        file.set_permissions(Permissions::from_mode(0o755))?;
        file.sync_all()?;
        checked(root.executable(rel(&stage), ROOT))?;
        Ok(())
    })();
    drop(file);
    if let Err(e) = staged {
        fs::remove_file(stage)?;
        return Err(e);
    }
    activate(&bin, &current, &release.version, restart)?;
    println!(
        "Hush {current} → {}. Daemon verified. {}",
        release.version, release.notes
    );
    Ok(())
}

/// Exchange keeps both inodes. If rollback itself fails, keep the other
/// image in place for recovery instead of deleting the only working copy.
fn activate(
    bin: &Dir,
    current: &Version,
    next: &Version,
    restart: impl Fn(&Version) -> Result<()>,
) -> Result<()> {
    if let Err(error) = exchange(bin) {
        fs::remove_file(bin.path().join(STAGE))?;
        return Err(error);
    }
    if let Err(failure) = restart(next) {
        exchange(bin).with_context(|| {
            format!(
                "update failed ({failure:#}), rollback failed. Previous binary retained at {STAGE}"
            )
        })?;
        restart(current).with_context(|| {
            format!("update failed ({failure:#}), restored {current} on disk but could not verify service recovery")
        })?;
        fs::remove_file(bin.path().join(STAGE))?;
        bail!("update failed ({failure:#}). Rolled back to Hush {current}, daemon verified")
    }
    fs::remove_file(bin.path().join(STAGE)).context("updated, but could not remove the old image")
}

fn exchange(bin: &Dir) -> Result<()> {
    let fd = bin.fd().as_raw_fd();
    let stage = sys::c_path(STAGE.as_bytes())?;
    // SAFETY: both names are NUL-terminated and relative to the same
    // checked directory. Neither syscall follows the final component.
    unsafe {
        #[cfg(target_os = "linux")]
        let rc = libc::renameat2(
            fd,
            c"hush".as_ptr(),
            fd,
            stage.as_ptr(),
            libc::RENAME_EXCHANGE,
        );
        #[cfg(target_os = "macos")]
        let rc = libc::renameatx_np(fd, c"hush".as_ptr(), fd, stage.as_ptr(), libc::RENAME_SWAP);
        sys::check(rc).context("cannot atomically exchange Hush images")
    }
}

fn manager(program: &str, args: &[&str]) -> Result<String> {
    manager_within(15, program, args)
}

fn manager_within(seconds: u64, program: &str, args: &[&str]) -> Result<String> {
    let args = args.iter().map(|v| v.to_string()).collect::<Vec<_>>();
    let (status, stdout) = native_host::run_within(
        program,
        &args,
        None,
        native_io::Budget {
            time: Duration::from_secs(seconds),
            ..native_io::BUDGET
        },
    )?;
    ensure!(status == Some(0), "{program} failed ({status:?})");
    Ok(stdout)
}

fn health(wanted: &Version) -> Result<i32> {
    let pid: i32 = if cfg!(target_os = "macos") {
        let text = manager(
            "/bin/launchctl",
            &["print", &format!("system/{LAUNCHD_LABEL}")],
        )?;
        let mut values = super::macos::top_values(&text, "pid");
        let pid = values.next().context("launchd reports no pid")?.parse()?;
        ensure!(values.next().is_none(), "launchd reports multiple pids");
        pid
    } else {
        manager(
            "/usr/bin/systemctl",
            &["show", "--property=MainPID", "--value", UNIT_NAME],
        )?
        .trim()
        .parse()?
    };
    ensure!(pid > 1, "service is inactive");
    let gate = fs::symlink_metadata(ACTIVITY)?;
    let daemon = version::query(Path::new(SOCKET), pid, Path::new(BINARY))?;
    ensure!(
        daemon.activity == (gate.dev(), gate.ino()),
        "daemon uses a different activity lock"
    );
    ensure!(
        daemon.matches && daemon.version == wanted.to_string(),
        "expected Hush {wanted}, got {}",
        daemon.version
    );
    Ok(pid)
}

fn restart(wanted: &Version) -> Result<()> {
    if cfg!(target_os = "macos") {
        manager(
            "/bin/launchctl",
            &["kickstart", "-k", &format!("system/{LAUNCHD_LABEL}")],
        )?;
    } else {
        // systemctl waits for the job. Stopping it early leaves the job running, and a
        // rollback would race it. systemd gives a stop 90 seconds by default.
        manager_within(120, "/usr/bin/systemctl", &["restart", UNIT_NAME])?;
    }
    let until = Instant::now() + Duration::from_secs(130);
    loop {
        match health(wanted) {
            Ok(_) => return Ok(()),
            Err(error) if Instant::now() >= until => {
                return Err(error).context("daemon did not recover")
            }
            Err(_) => std::thread::sleep(Duration::from_millis(300)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::broker::private_temp_harness::PrivateTemp;

    #[test]
    fn activation_commits_only_after_health_or_restores_and_rechecks_the_old_image() {
        let root = PrivateTemp::new("swap");
        let dir = checked(Dir::open_root(
            root.path(),
            crate::install::fixture_harness::owner(),
        ))
        .unwrap();
        let image = root.path().join("hush");
        let staged = root.path().join(STAGE);
        let old = Version::new(1, 0, 0);
        let new = Version::new(2, 0, 0);
        for healthy in [false, true] {
            fs::write(&image, old.to_string()).unwrap();
            fs::write(&staged, new.to_string()).unwrap();
            let calls = std::cell::RefCell::new(Vec::new());
            let result = activate(&dir, &old, &new, |expected| {
                let active = fs::read_to_string(&image)?;
                assert_eq!(active, expected.to_string());
                calls.borrow_mut().push(active);
                ensure!(healthy || expected == &old, "daemon did not start");
                Ok(())
            });
            assert_eq!(healthy, result.is_ok());
            let want = if healthy {
                vec![new.to_string()]
            } else {
                vec![new.to_string(), old.to_string()]
            };
            assert_eq!(calls.into_inner(), want);
            assert_eq!(fs::read_to_string(&image).unwrap(), *want.last().unwrap());
            assert!(!staged.exists());
        }
    }
}
