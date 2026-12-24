//! Names one running program: the process behind a connection and the moment
//! it started. Process ids are reused. An id with its start time is not.

use super::peercred::PeerCredentials;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Caller {
    uid: u32,
    pid: i32,
    started: (u64, u64),
}

impl Caller {
    /// Read when the connection is accepted, before any request.
    pub(crate) fn connected(peer: PeerCredentials) -> Option<Self> {
        Some(Self {
            uid: peer.uid,
            pid: peer.pid,
            started: started_at(peer.pid)?,
        })
    }

    /// False once the program ended, even when its process id is in use again.
    pub(crate) fn is_running(self) -> bool {
        started_at(self.pid) == Some(self.started)
    }

    #[cfg(test)]
    pub(crate) fn fake(pid: i32, started: u64) -> Self {
        Self {
            uid: 501,
            pid,
            started: (started, 0),
        }
    }
}

/// Start time in clock ticks since boot, field 22 of `/proc/<pid>/stat`.
#[cfg(target_os = "linux")]
fn started_at(pid: i32) -> Option<(u64, u64)> {
    parse_start_ticks(&std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
}

#[cfg(target_os = "linux")]
fn parse_start_ticks(stat: &str) -> Option<(u64, u64)> {
    let fields = stat.get(stat.rfind(')')? + 1..)?;
    Some((fields.split_whitespace().nth(19)?.parse().ok()?, 0))
}

/// Start time in seconds and microseconds from the kernel's process record.
#[cfg(target_os = "macos")]
fn started_at(pid: i32) -> Option<(u64, u64)> {
    let info = super::tty::process_info(pid)?;
    Some((info.pbi_start_tvsec, info.pbi_start_tvusec))
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn started_at(_pid: i32) -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reused_process_id_is_another_program() {
        let own = PeerCredentials {
            uid: 501,
            gid: 20,
            pid: std::process::id() as i32,
        };
        let caller = Caller::connected(own).expect("own start time");
        assert!(caller.is_running());
        let earlier = Caller {
            started: (caller.started.0 - 1, caller.started.1),
            ..caller
        };
        assert!(!earlier.is_running(), "the id alone was trusted");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn start_time_survives_hostile_command_names() {
        let stat = "42 (a) b) S 1 42 42 34819 42 4194560 1 2 3 4 5 6 7 8 20 0 1 0 987654 11 12";
        assert_eq!(parse_start_ticks(stat), Some((987_654, 0)));
        assert_eq!(parse_start_ticks("42 (short) S 1 42"), None);
    }
}
