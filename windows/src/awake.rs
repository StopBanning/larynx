//! How long a recording has been running, not counting time the computer was asleep.
//!
//! Windows' clock runs on through sleep. A meeting left recording overnight was filled up with eight hours of silence
//! the moment the lid opened, written from memory in one go.

use std::time::{Duration, Instant};

/// Longer than any pause of a loop that looks at the clock every second or faster: the computer was asleep.
const ASLEEP: Duration = Duration::from_secs(30);

pub struct AwakeClock {
    last: Instant,
    awake: Duration,
}

impl AwakeClock {
    pub fn new(now: Instant) -> Self {
        AwakeClock { last: now, awake: Duration::ZERO }
    }

    /// Call it at least every few seconds. Returns the time awake so far.
    pub fn tick(&mut self, now: Instant) -> Duration {
        let step = now.saturating_duration_since(self.last);
        self.last = now;
        if step < ASLEEP {
            self.awake += step;
        }
        self.awake
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn time_asleep_is_not_counted() {
        let start = Instant::now();
        let at = |s: u64| start + Duration::from_secs(s);
        let mut c = AwakeClock::new(start);
        for s in 1..=60 {
            c.tick(at(s));
        }
        assert_eq!(c.tick(at(61)), Duration::from_secs(61));
        // The lid is closed for eight hours.
        assert_eq!(c.tick(at(61 + 8 * 3600)), Duration::from_secs(61));
        assert_eq!(c.tick(at(62 + 8 * 3600)), Duration::from_secs(62));
        // A busy computer that skips a few seconds still counts them.
        assert_eq!(c.tick(at(72 + 8 * 3600)), Duration::from_secs(72));
    }
}
