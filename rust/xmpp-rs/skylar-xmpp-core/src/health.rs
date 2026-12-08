//! The "connection unstable" signal for the UI.
//!
//! The connection counts as unstable when either
//! - acks lag: while online, a message written to the stream has had no
//!   server ack (XEP-0198), or an IQ request no reply, for [`ACK_LAG`]; or
//! - reconnects repeat: the link dropped [`FLAP_DROPS`] times within
//!   [`FLAP_WINDOW`].
//!
//! `Unstable` is emitted when the first condition starts (with the reason),
//! `Stable` once, while online, when none holds any more. Going offline is
//! reported separately (`Connecting`), so the UI can show "reconnecting"
//! and "unstable" independently.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

pub(crate) const ACK_LAG: Duration = Duration::from_secs(10);
pub(crate) const FLAP_WINDOW: Duration = Duration::from_secs(120);
pub(crate) const FLAP_DROPS: usize = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum HealthChange {
    Unstable(String),
    Stable,
}

#[derive(Debug, Default)]
pub(crate) struct Health {
    drops: VecDeque<Instant>,
    unstable: bool,
}

impl Health {
    /// The link dropped.
    pub(crate) fn link_lost(&mut self, now: Instant) {
        self.drops.push_back(now);
    }

    fn recent_drops(&mut self, now: Instant) -> usize {
        while self
            .drops
            .front()
            .is_some_and(|t| now.saturating_duration_since(*t) > FLAP_WINDOW)
        {
            self.drops.pop_front();
        }
        self.drops.len()
    }

    /// Re-evaluates; returns a change to report, if any. `oldest_unanswered`
    /// is when the oldest unacked message or unanswered IQ was sent.
    pub(crate) fn evaluate(
        &mut self,
        now: Instant,
        online: bool,
        oldest_unanswered: Option<Instant>,
    ) -> Option<HealthChange> {
        let drops = self.recent_drops(now);
        let lag = online
            && oldest_unanswered.is_some_and(|t| now.saturating_duration_since(t) >= ACK_LAG);
        let reason = if drops >= FLAP_DROPS {
            Some(format!(
                "The connection dropped {drops} times in the last {} s",
                FLAP_WINDOW.as_secs()
            ))
        } else if lag {
            Some(format!("The server has not answered for {} s", ACK_LAG.as_secs()))
        } else {
            None
        };
        match (self.unstable, reason) {
            (false, Some(reason)) => {
                self.unstable = true;
                Some(HealthChange::Unstable(reason))
            }
            (true, None) if online => {
                self.unstable = false;
                Some(HealthChange::Stable)
            }
            _ => None,
        }
    }

    #[cfg(test)]
    pub(crate) fn is_unstable(&self) -> bool {
        self.unstable
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lagging_acks_make_it_unstable_until_answered() {
        let mut h = Health::default();
        let t0 = Instant::now();
        assert_eq!(h.evaluate(t0, true, Some(t0)), None);
        assert_eq!(h.evaluate(t0 + Duration::from_secs(9), true, Some(t0)), None);
        assert!(matches!(
            h.evaluate(t0 + ACK_LAG, true, Some(t0)),
            Some(HealthChange::Unstable(r)) if r.contains("not answered")
        ));
        assert!(h.is_unstable());
        // Reported once.
        assert_eq!(h.evaluate(t0 + Duration::from_secs(11), true, Some(t0)), None);
        // Ack arrives.
        assert_eq!(h.evaluate(t0 + Duration::from_secs(12), true, None), Some(HealthChange::Stable));
        assert!(!h.is_unstable());
    }

    #[test]
    fn lag_does_not_count_while_offline() {
        let mut h = Health::default();
        let t0 = Instant::now();
        assert_eq!(h.evaluate(t0 + Duration::from_secs(60), false, Some(t0)), None);
    }

    #[test]
    fn repeated_drops_make_it_unstable_for_the_window() {
        let mut h = Health::default();
        let t0 = Instant::now();
        h.link_lost(t0);
        h.link_lost(t0 + Duration::from_secs(10));
        assert_eq!(h.evaluate(t0 + Duration::from_secs(11), true, None), None);
        h.link_lost(t0 + Duration::from_secs(20));
        assert!(matches!(
            h.evaluate(t0 + Duration::from_secs(21), false, None),
            Some(HealthChange::Unstable(r)) if r.contains("dropped 3 times")
        ));
        // Stable is only reported while online.
        assert_eq!(h.evaluate(t0 + Duration::from_secs(200), false, None), None);
        assert_eq!(h.evaluate(t0 + Duration::from_secs(201), true, None), Some(HealthChange::Stable));
    }
}
