use jiff::{SignedDuration, Timestamp};
use std::time::Duration;

/// Converts a portal-supplied unix timestamp to a [`Timestamp`].
///
/// `unix_ts` is untrusted: if it is out of `Timestamp` range, log a warning and
/// fall back to a 1-day expiry so access remains time-bounded.
pub fn timestamp_at(unix_ts: Duration, now: Timestamp) -> Timestamp {
    SignedDuration::try_from(unix_ts)
        .ok()
        .and_then(|d| Timestamp::from_duration(d).ok())
        .unwrap_or_else(|| {
            tracing::warn!(
                ?unix_ts,
                "unix timestamp out of `Timestamp` range; falling back to 1 day expiry",
            );
            now + Duration::from_secs(86400)
        })
}
