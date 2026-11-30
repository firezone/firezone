use std::time::Duration;
use jiff::Timestamp;

/// Maps portal-supplied unix timestamps (`Duration` since `UNIX_EPOCH`) to
/// monotonic [`Timestamp`]s.
///
/// Captures an `Timestamp` and a unix timestamp at startup, then converts
/// later portal timestamps by applying the elapsed delta to the captured
/// baseline `Timestamp`.
#[derive(Debug, Clone, Copy)]
pub struct UnixTsClock {
    start_instant: Timestamp,
    start_unix_ts: Duration,
}

impl UnixTsClock {
    pub fn new(now: Timestamp, unix_ts: Duration) -> Self {
        Self {
            start_instant: now,
            start_unix_ts: unix_ts,
        }
    }

    /// Map a unix timestamp to an [`Timestamp`].
    ///
    /// `unix_ts` arrives from the portal and is therefore untrusted:
    /// - if it predates `start_unix_ts`, clamp to `start_instant` so the
    ///   resource is already expired against any later `now`;
    /// - if it would overflow `Timestamp`, log a warning and fall back to a
    ///   1-day expiry so access remains time-bounded.
    pub fn instant_at(&self, unix_ts: Duration, now: Timestamp) -> Timestamp {
        if unix_ts < self.start_unix_ts {
            tracing::warn!(
                ?unix_ts,
                start_unix_ts = ?self.start_unix_ts,
                "unix timestamp predates startup; treating as already expired",
            );
            return self.start_instant;
        }

        self.start_instant
            .checked_add(unix_ts - self.start_unix_ts)
            .unwrap_or_else(|_| {
                tracing::warn!(
                    ?unix_ts,
                    "unix timestamp out of `Timestamp` range; falling back to 1 day expiry",
                );
                now + Duration::from_secs(86400)
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forward_offset() {
        let now = Timestamp::constant(1_700_000_000, 0);
        let baseline_unix = Duration::from_secs(1_700_000_000);
        let clock = UnixTsClock::new(now, baseline_unix);
        let later_unix = baseline_unix + Duration::from_secs(30);
        assert_eq!(
            clock.instant_at(later_unix, now),
            now + Duration::from_secs(30)
        );
    }

    #[test]
    fn past_timestamp_clamps_to_start() {
        let now = Timestamp::constant(1_700_000_000, 0);
        let baseline_unix = Duration::from_secs(1_700_000_000);
        let clock = UnixTsClock::new(now, baseline_unix);
        let earlier_unix = baseline_unix - Duration::from_secs(10);
        assert_eq!(
            clock.instant_at(earlier_unix, now + Duration::from_secs(60)),
            now
        );
    }
}
