//! Best-effort diagnostics for a busy broker. The activity lock, never a
//! process snapshot, decides whether an update may proceed.
pub(super) fn busy(parent: i32) -> String {
    let mut message = String::from(
        "a hush run or another operation is active. Nothing stopped. Wait for it to finish. \
         For permanent runs, follow the maintenance steps in docs/updates.md.",
    );
    for (pid, name) in children(parent) {
        // Process names are untrusted. Keep control characters off the terminal.
        let name: String = name
            .chars()
            .map(|c| {
                if c.is_ascii_graphic() || c == ' ' {
                    c
                } else {
                    '?'
                }
            })
            .collect();
        message.push_str(&format!("\n  {name} (pid {pid})"));
    }
    message
}

#[cfg(target_os = "linux")]
fn children(parent: i32) -> Vec<(i32, String)> {
    // A run may have been launched by any daemon thread. Read kernel names
    // and parent IDs, never cmdline or environ.
    std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let pid = entry.file_name().to_str()?.parse::<i32>().ok()?;
            let bytes = std::fs::read(entry.path().join("status")).ok()?;
            let status = String::from_utf8_lossy(&bytes);
            let ppid = status.lines().find_map(|line| line.strip_prefix("PPid:"))?;
            if ppid.trim().parse::<i32>().ok()? != parent {
                return None;
            }
            let name = status.lines().next()?.strip_prefix("Name:\t")?;
            Some((pid, name.to_owned()))
        })
        .collect()
}

#[cfg(target_os = "macos")]
fn children(parent: i32) -> Vec<(i32, String)> {
    // Allow room for transient provider processes in addition to active runs.
    let mut pids = [0i32; 128];
    let bytes = std::mem::size_of_val(&pids) as i32;
    // SAFETY: the buffer holds exactly 'bytes' writable bytes.
    if unsafe { libc::proc_listchildpids(parent, pids.as_mut_ptr().cast(), bytes) } <= 0 {
        return Vec::new();
    }
    pids.into_iter()
        .filter(|pid| *pid > 0)
        .filter_map(|pid| {
            // SAFETY: proc_bsdinfo is plain data. Check the complete result and
            // parent again in case the pid was reused between system calls.
            let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
            let size = std::mem::size_of_val(&info) as i32;
            // SAFETY: info is writable for size bytes.
            let written = unsafe {
                libc::proc_pidinfo(
                    pid,
                    libc::PROC_PIDTBSDINFO,
                    0,
                    (&mut info as *mut libc::proc_bsdinfo).cast(),
                    size,
                )
            };
            if written != size || info.pbi_ppid != parent as u32 {
                return None;
            }
            let name: Vec<_> = info
                .pbi_name
                .iter()
                .take_while(|&&c| c != 0)
                .map(|&c| c as u8)
                .collect();
            Some((pid, String::from_utf8_lossy(&name).into_owned()))
        })
        .collect()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn children(_: i32) -> Vec<(i32, String)> {
    Vec::new()
}

#[cfg(all(test, any(target_os = "linux", target_os = "macos")))]
#[path = "children_tests.rs"]
mod tests;
