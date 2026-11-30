use jiff::{SignedDuration, Timestamp};
use std::{
    fmt,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tracing_subscriber::fmt::{format::Writer, time::FormatTime};

/// A device that allows us to travel into the future.
#[derive(Debug, Clone)]
pub struct Clock {
    anchor: clock::Anchor,
    now: Arc<Mutex<Timestamp>>,
}

impl FormatTime for Clock {
    fn format_time(&self, w: &mut Writer<'_>) -> fmt::Result {
        let e = self.elapsed();
        write!(w, "{:3}.{:03}s", e.as_secs(), e.subsec_millis())
    }
}

impl Clock {
    pub fn new(instant: Instant, timestamp: Timestamp) -> Self {
        Self {
            anchor: clock::Anchor { timestamp, instant },
            now: Arc::new(Mutex::new(timestamp)),
        }
    }

    pub fn anchor(&self) -> clock::Anchor {
        self.anchor
    }

    const SMALL_TICK: Duration = Duration::from_millis(10);
    const LARGE_TICK: Duration = Duration::from_millis(100);

    pub fn now(&self) -> Timestamp {
        *self.now.lock().unwrap()
    }

    pub(crate) fn small_tick(&self) {
        self.tick(Self::SMALL_TICK);
    }

    /// Advance to the first `LARGE_TICK` grid point at or after `target` in a
    /// single step. The landing point is identical to repeatedly calling
    /// `tick(Self::LARGE_TICK)` until `now >= target`, so this only skips
    /// intermediate stops at which nothing is due.
    pub(crate) fn advance_until(&self, target: Timestamp) {
        let elapsed = Duration::try_from(target.duration_since(self.now())).unwrap_or_default();
        let ticks = elapsed
            .as_nanos()
            .div_ceil(Self::LARGE_TICK.as_nanos())
            .max(1);
        let ticks = u32::try_from(ticks).unwrap_or(u32::MAX);

        self.tick(Self::LARGE_TICK * ticks);
    }

    /// Jump straight to `target`, landing exactly on it, or do nothing if we are
    /// already at or past it. Unlike [`Self::advance_until`] this never advances
    /// when the target has already been reached and does not round to the grid.
    pub(crate) fn skip_to(&self, target: Timestamp) {
        let remaining = Duration::try_from(target.duration_since(self.now())).unwrap_or_default();

        if !remaining.is_zero() {
            self.tick(remaining);
        }
    }

    pub(crate) fn tick(&self, tick: Duration) {
        {
            *self.now.lock().unwrap() += tick;
        }

        if self.elapsed().subsec_millis() == 0 {
            tracing::trace!("Tick");
        }
    }

    fn elapsed(&self) -> SignedDuration {
        self.now().duration_since(self.anchor.timestamp)
    }
}
