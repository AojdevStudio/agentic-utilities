//! Remembers that a human typed the password into one running program, so its
//! next reveal or copy does not ask again. Only the fact is kept, never the
//! password. Edit and delete always ask.

use super::caller::Caller;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

/// Counted from the typed password. A reveal or copy in between does not extend it.
pub(crate) const REMEMBER_FOR: Duration = Duration::from_secs(15 * 60);

pub(crate) struct Remembered {
    window: Duration,
    approved: Mutex<Vec<(Caller, Duration)>>,
}

impl Remembered {
    pub(crate) fn new(window: Duration) -> Self {
        Self {
            window,
            approved: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn covers(&self, caller: Option<Caller>) -> bool {
        match (running(caller), now()) {
            (Some(caller), Some(now)) => self.covers_at(caller, now),
            _ => false,
        }
    }

    pub(crate) fn remember(&self, caller: Option<Caller>) {
        if let (Some(caller), Some(now)) = (running(caller), now()) {
            self.remember_at(caller, now);
        }
    }

    fn covers_at(&self, caller: Caller, now: Duration) -> bool {
        let mut approved = self.approved.lock().unwrap_or_else(PoisonError::into_inner);
        approved.retain(|(_, at)| now.checked_sub(*at).is_some_and(|age| age < self.window));
        approved.iter().any(|(known, _)| *known == caller)
    }

    fn remember_at(&self, caller: Caller, now: Duration) {
        let mut approved = self.approved.lock().unwrap_or_else(PoisonError::into_inner);
        approved.retain(|(known, at)| {
            *known != caller && now.checked_sub(*at).is_some_and(|age| age < self.window)
        });
        approved.push((caller, now));
    }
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
        let (remembered, caller) = (Remembered::new(REMEMBER_FOR), Caller::fake(1, 7));
        assert!(!remembered.covers_at(caller, minutes(100)));
        remembered.remember_at(caller, minutes(100));
        assert!(remembered.covers_at(caller, minutes(114)));
        assert!(
            !remembered.covers_at(caller, minutes(115)),
            "use extended the window"
        );
        remembered.remember_at(caller, minutes(120));
        assert!(remembered.covers_at(caller, minutes(130)));
    }

    #[test]
    fn another_program_is_not_covered_even_with_the_same_process_id() {
        let remembered = Remembered::new(REMEMBER_FOR);
        remembered.remember_at(Caller::fake(1, 7), minutes(1));
        assert!(!remembered.covers_at(Caller::fake(2, 7), minutes(1)));
        assert!(!remembered.covers_at(Caller::fake(1, 8), minutes(1)));
    }

    #[test]
    fn a_clock_that_went_back_forgets() {
        let (remembered, caller) = (Remembered::new(REMEMBER_FOR), Caller::fake(1, 7));
        remembered.remember_at(caller, minutes(50));
        assert!(!remembered.covers_at(caller, minutes(40)));
    }
}
