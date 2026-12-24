//! Names one terminal window from kernel evidence, so a remembered password
//! stays with the window it was typed in.

use super::peercred::PeerCredentials;
#[cfg(target_os = "macos")]
use super::tty::process_info;
use super::tty::{device_number, fstat};
use std::os::fd::BorrowedFd;

/// One login session on one terminal, as the kernel records it. The start time
/// of the session leader tells a new window from an old one with reused numbers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TerminalSession {
    uid: u32,
    device: u64,
    leader: i32,
    started: (u64, u64),
}

#[cfg(test)]
impl TerminalSession {
    pub(crate) fn fake(leader: i32) -> Self {
        Self {
            uid: 501,
            device: 1,
            leader,
            started: (1, 0),
        }
    }
}

/// The peer's session on a checked terminal. `None` when the session leader is
/// gone, and then nothing is remembered.
pub(crate) fn terminal_session(
    fd: BorrowedFd<'_>,
    peer: PeerCredentials,
) -> Option<TerminalSession> {
    // SAFETY: getsid only reads the kernel's process record.
    let leader = unsafe { libc::getsid(peer.pid) };
    if leader <= 0 {
        return None;
    }
    Some(TerminalSession {
        uid: peer.uid,
        device: device_number(&fstat(fd)?),
        leader,
        started: started_at(leader)?,
    })
}

/// Linux start time in clock ticks since boot, field 22 of `/proc/<pid>/stat`.
#[cfg(target_os = "linux")]
fn started_at(pid: i32) -> Option<(u64, u64)> {
    parse_start_ticks(&std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
}

#[cfg(target_os = "linux")]
fn parse_start_ticks(stat: &str) -> Option<(u64, u64)> {
    let fields = stat.get(stat.rfind(')')? + 1..)?;
    Some((fields.split_whitespace().nth(19)?.parse().ok()?, 0))
}

#[cfg(target_os = "macos")]
fn started_at(pid: i32) -> Option<(u64, u64)> {
    let info = process_info(pid)?;
    Some((info.pbi_start_tvsec, info.pbi_start_tvusec))
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn started_at(_pid: i32) -> Option<(u64, u64)> {
    None
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    #[test]
    fn start_time_survives_hostile_command_names() {
        let stat = "42 (a) b) S 1 42 42 34819 42 4194560 1 2 3 4 5 6 7 8 20 0 1 0 987654 11 12";
        assert_eq!(parse_start_ticks(stat), Some((987_654, 0)));
        assert_eq!(parse_start_ticks("42 (short) S 1 42"), None);
    }
}
