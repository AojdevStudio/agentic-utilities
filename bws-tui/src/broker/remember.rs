//! Remembers that a human typed the password, so the next reveal or copy on the
//! same terminal does not ask again. Only the fact is kept, never the password.
//! Edit and delete always ask.

use super::tty_session::TerminalSession;
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

/// Counted from the typed password. A reveal or copy in between does not extend it.
pub(crate) const REMEMBER_FOR: Duration = Duration::from_secs(15 * 60);

pub(crate) struct Remembered {
    window: Duration,
    approved: Mutex<Vec<(TerminalSession, Duration)>>,
}

impl Remembered {
    pub(crate) fn new(window: Duration) -> Self {
        Self {
            window,
            approved: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn covers(&self, session: TerminalSession) -> bool {
        now().is_some_and(|now| self.covers_at(session, now))
    }

    pub(crate) fn remember(&self, session: TerminalSession) {
        if let Some(now) = now() {
            self.remember_at(session, now);
        }
    }

    fn covers_at(&self, session: TerminalSession, now: Duration) -> bool {
        let mut approved = self.approved.lock().unwrap_or_else(PoisonError::into_inner);
        approved.retain(|(_, at)| now.checked_sub(*at).is_some_and(|age| age < self.window));
        approved.iter().any(|(known, _)| *known == session)
    }

    fn remember_at(&self, session: TerminalSession, now: Duration) {
        let mut approved = self.approved.lock().unwrap_or_else(PoisonError::into_inner);
        approved.retain(|(known, at)| {
            *known != session && now.checked_sub(*at).is_some_and(|age| age < self.window)
        });
        approved.push((session, now));
    }
}

/// Time since boot, with sleep. `Instant` stops while the machine sleeps, which
/// would leave a closed laptop approved.
fn now() -> Option<Duration> {
    #[cfg(target_os = "linux")]
    const CLOCK: libc::clockid_t = libc::CLOCK_BOOTTIME;
    #[cfg(not(target_os = "linux"))]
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

#[cfg(test)]
mod tests {
    use super::*;

    fn minutes(count: u64) -> Duration {
        Duration::from_secs(count * 60)
    }

    #[test]
    fn a_password_lasts_fifteen_minutes_from_when_it_was_typed() {
        let (remembered, session) = (Remembered::new(REMEMBER_FOR), TerminalSession::fake(1));
        assert!(!remembered.covers_at(session, minutes(100)));
        remembered.remember_at(session, minutes(100));
        assert!(remembered.covers_at(session, minutes(114)));
        assert!(
            !remembered.covers_at(session, minutes(115)),
            "use extended the window"
        );
        remembered.remember_at(session, minutes(120));
        assert!(remembered.covers_at(session, minutes(130)));
    }

    #[test]
    fn another_terminal_session_is_not_covered() {
        let remembered = Remembered::new(REMEMBER_FOR);
        remembered.remember_at(TerminalSession::fake(1), minutes(1));
        assert!(!remembered.covers_at(TerminalSession::fake(2), minutes(1)));
    }

    #[test]
    fn a_clock_that_went_back_forgets() {
        let (remembered, session) = (Remembered::new(REMEMBER_FOR), TerminalSession::fake(1));
        remembered.remember_at(session, minutes(50));
        assert!(!remembered.covers_at(session, minutes(40)));
    }
}
