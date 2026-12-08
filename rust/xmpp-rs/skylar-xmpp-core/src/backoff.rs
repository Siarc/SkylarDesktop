//! Reconnect delays: exponential backoff with jitter.
//!
//! Upstream tokio-xmpp doubles from 1 s to 30 s with no jitter, so every
//! client of a restarted server comes back at the same instant. We use
//! "equal jitter": the n-th retry waits a random time in `[d/2, d]` with
//! `d = min(cap, base * 2^n)`, capped at 60 s.

use std::time::Duration;

pub(crate) const BASE: Duration = Duration::from_secs(1);
pub(crate) const CAP: Duration = Duration::from_secs(60);

/// Small non-cryptographic generator (SplitMix64); jitter needs no more.
#[derive(Debug, Clone)]
pub(crate) struct Jitter(u64);

impl Jitter {
    #[cfg(test)]
    pub(crate) fn seeded(seed: u64) -> Self {
        Self(seed)
    }

    pub(crate) fn from_clock() -> Self {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0x5eed);
        let addr = &nanos as *const u64 as u64;
        Self(nanos ^ addr.rotate_left(17))
    }

    pub(crate) fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// Uniform in `[0, 1)`.
    pub(crate) fn unit(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / (1u64 << 53) as f64
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Backoff {
    failures: u32,
    base: Duration,
    cap: Duration,
    jitter: Jitter,
}

impl Backoff {
    pub(crate) fn new(jitter: Jitter) -> Self {
        Self {
            failures: 0,
            base: BASE,
            cap: CAP,
            jitter,
        }
    }

    /// The upper bound of the next delay, without jitter.
    pub(crate) fn ceiling(&self) -> Duration {
        let factor = 1u32.checked_shl(self.failures.min(16)).unwrap_or(u32::MAX);
        self.base.saturating_mul(factor).min(self.cap)
    }

    /// Delay before the next attempt; each call counts one more failure.
    pub(crate) fn next_delay(&mut self) -> Duration {
        let ceiling = self.ceiling();
        self.failures = self.failures.saturating_add(1);
        let half = ceiling / 2;
        half + half.mul_f64(self.jitter.unit())
    }

    /// Back to the shortest delay (after a stable connection, or when the
    /// app asks to reconnect now).
    pub(crate) fn reset(&mut self) {
        self.failures = 0;
    }

    #[cfg(test)]
    pub(crate) fn failures(&self) -> u32 {
        self.failures
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grows_exponentially_with_jitter_and_caps_at_60s() {
        let mut b = Backoff::new(Jitter::seeded(42));
        let mut ceilings = Vec::new();
        for _ in 0..10 {
            let ceiling = b.ceiling();
            let d = b.next_delay();
            assert!(d >= ceiling / 2 && d <= ceiling, "{d:?} not in [{:?}, {ceiling:?}]", ceiling / 2);
            ceilings.push(ceiling.as_secs());
        }
        assert_eq!(ceilings, [1, 2, 4, 8, 16, 32, 60, 60, 60, 60]);
        // Far past the cap it stays capped (no overflow).
        for _ in 0..100 {
            assert!(b.next_delay() <= CAP);
        }
    }

    #[test]
    fn jitter_spreads_clients_apart() {
        let delays: Vec<Duration> = (0..20)
            .map(|seed| {
                let mut b = Backoff::new(Jitter::seeded(seed));
                for _ in 0..5 {
                    b.next_delay();
                }
                b.next_delay()
            })
            .collect();
        let distinct: std::collections::BTreeSet<_> = delays.iter().map(|d| d.as_millis()).collect();
        assert!(distinct.len() > 15, "delays should differ: {delays:?}");
        assert!(delays.iter().all(|d| *d >= Duration::from_secs(16) && *d <= Duration::from_secs(32)));
    }

    #[test]
    fn reset_starts_over() {
        let mut b = Backoff::new(Jitter::seeded(1));
        for _ in 0..6 {
            b.next_delay();
        }
        assert_eq!(b.failures(), 6);
        b.reset();
        assert_eq!(b.ceiling(), BASE);
        assert!(b.next_delay() <= BASE);
    }

    #[test]
    fn unit_is_in_range() {
        let mut j = Jitter::from_clock();
        for _ in 0..1000 {
            let u = j.unit();
            assert!((0.0..1.0).contains(&u));
        }
    }
}
