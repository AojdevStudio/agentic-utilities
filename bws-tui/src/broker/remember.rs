//! Remembers that a human typed the password into one running program, so its
//! next reveal or copy does not ask again. Only the fact is kept, never the
//! password. Edit and delete always ask.

use super::caller::Caller;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

/// Counted from the typed password. A reveal or copy in between does not extend it.
pub(crate) const REMEMBER_FOR: Duration = Duration::from_secs(15 * 60);

pub(crate) struct Remembered {
    window: Duration,
    approved: Mutex<Vec<Approval>>,
}

impl Remembered {
    pub(crate) fn new(window: Duration) -> Self {
        Self {
            window,
            approved: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn covers(&self, caller: Option<Caller>) -> bool {
        let mut approved = self.approved();
        match (running(caller), now()) {
            (Some(caller), Some(now)) => covers_at(&mut approved, self.window, caller, now),
            _ => false,
        }
    }

    pub(crate) fn remember(&self, caller: Option<Caller>) {
        let mut approved = self.approved();
        if let (Some(caller), Some(now)) = (running(caller), now()) {
            remember_at(&mut approved, self.window, caller, now);
        }
    }

    /// Callers read the clock while they hold this, so entries stay in time order.
    fn approved(&self) -> MutexGuard<'_, Vec<Approval>> {
        self.approved.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

type Approval = (Caller, Duration);

fn covers_at(
    approved: &mut Vec<Approval>,
    window: Duration,
    caller: Caller,
    now: Duration,
) -> bool {
    approved.retain(|(_, at)| now.checked_sub(*at).is_some_and(|age| age < window));
    approved.iter().any(|(known, _)| *known == caller)
}

fn remember_at(approved: &mut Vec<Approval>, window: Duration, caller: Caller, now: Duration) {
    approved.retain(|(known, _)| *known != caller);
    covers_at(approved, window, caller, now);
    approved.push((caller, now));
}

fn running(caller: Option<Caller>) -> Option<Caller> {
    caller.filter(|caller| caller.is_running())
}

/// Time since boot, with sleep. `Instant` stops while the machine sleeps, which
/// would leave a closed laptop approved.
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn now() -> Option<Duration> {
    #[cfg(target_os = "linux")]
    const CLOCK: libc::clockid_t = libc::CLOCK_BOOTTIME;
    #[cfg(target_os = "macos")]
    const CLOCK: libc::clockid_t = libc::CLOCK_MONOTONIC;
    let mut time = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: clock_gettime writes into a valid timespec.
    if unsafe { libc::clock_gettime(CLOCK, &mut time) } != 0 {
        return None;
    }
    Some(Duration::new(
        time.tv_sec.try_into().ok()?,
        time.tv_nsec.try_into().ok()?,
    ))
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn now() -> Option<Duration> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn minutes(count: u64) -> Duration {
        Duration::from_secs(count * 60)
    }

    #[test]
    fn a_password_lasts_fifteen_minutes_from_when_it_was_typed() {
        let (mut approved, caller) = (Vec::new(), Caller::fake(1, 7));
        assert!(!covers_at(
            &mut approved,
            REMEMBER_FOR,
            caller,
            minutes(100)
        ));
        remember_at(&mut approved, REMEMBER_FOR, caller, minutes(100));
        assert!(covers_at(&mut approved, REMEMBER_FOR, caller, minutes(114)));
        assert!(
            !covers_at(&mut approved, REMEMBER_FOR, caller, minutes(115)),
            "use extended the window"
        );
        remember_at(&mut approved, REMEMBER_FOR, caller, minutes(120));
        assert!(covers_at(&mut approved, REMEMBER_FOR, caller, minutes(130)));
    }

    #[test]
    fn another_program_is_not_covered_even_with_the_same_process_id() {
        let mut approved = Vec::new();
        remember_at(&mut approved, REMEMBER_FOR, Caller::fake(1, 7), minutes(1));
        assert!(!covers_at(
            &mut approved,
            REMEMBER_FOR,
            Caller::fake(2, 7),
            minutes(1)
        ));
        assert!(!covers_at(
            &mut approved,
            REMEMBER_FOR,
            Caller::fake(1, 8),
            minutes(1)
        ));
    }

    #[test]
    fn a_clock_that_went_back_forgets() {
        let (mut approved, caller) = (Vec::new(), Caller::fake(1, 7));
        remember_at(&mut approved, REMEMBER_FOR, caller, minutes(50));
        assert!(!covers_at(&mut approved, REMEMBER_FOR, caller, minutes(40)));
    }
}
