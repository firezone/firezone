use jiff::Timestamp;
use std::{
    fmt,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime},
};
use tracing_subscriber::fmt::{format::Writer, time::FormatTime};

/// A device that allows us to travel into the future.
#[derive(Debug, Clone)]
pub struct Clock {
    start: Instant,
    utc_start: Timestamp,
    now: Arc<Mutex<(Instant, Timestamp)>>,
}

impl FormatTime for Clock {
    fn format_time(&self, w: &mut Writer<'_>) -> fmt::Result {
        let e = self.elapsed();
        write!(w, "{:3}.{:03}s", e.as_secs(), e.subsec_millis())
    }
}

impl Clock {
    pub fn new(start: Instant, utc_start: Timestamp) -> Self {
        Self {
            start,
            utc_start,
            now: Arc::new(Mutex::new((start, utc_start))),
        }
    }

    pub fn anchor(&self) -> clock::Anchor {
        clock::Anchor {
            timestamp: self.utc_start,
            instant: self.start,
        }
    }

    const SMALL_TICK: Duration = Duration::from_millis(10);
    const LARGE_TICK: Duration = Duration::from_millis(100);

    pub fn now<T>(&self) -> T
    where
        T: PickNow,
    {
        let (now, utc_now) = *self.now.lock().unwrap();

        T::pick_now(now, utc_now)
    }

    pub(crate) fn small_tick(&self) {
        self.tick(Self::SMALL_TICK);
    }

    /// Advance to the first `LARGE_TICK` grid point at or after `target` in a
    /// single step. The landing point is identical to repeatedly calling
    /// `tick(Self::LARGE_TICK)` until `now >= target`, so this only skips
    /// intermediate stops at which nothing is due.
    pub(crate) fn advance_until(&self, target: Timestamp) {
        let elapsed =
            Duration::try_from(target.duration_since(self.now::<Timestamp>())).unwrap_or_default();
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
        let remaining =
            Duration::try_from(target.duration_since(self.now::<Timestamp>())).unwrap_or_default();

        if !remaining.is_zero() {
            self.tick(remaining);
        }
    }

    pub(crate) fn tick(&self, tick: Duration) {
        {
            let mut guard = self.now.lock().unwrap();

            guard.0 += tick;
            guard.1 += tick;
        }

        if self.elapsed().subsec_millis() == 0 {
            tracing::trace!("Tick");
        }
    }

    fn elapsed(&self) -> Duration {
        self.now::<Instant>().duration_since(self.start)
    }
}

pub trait PickNow {
    fn pick_now(now: Instant, utc_now: Timestamp) -> Self;
}

impl PickNow for Instant {
    fn pick_now(now: Instant, _: Timestamp) -> Self {
        now
    }
}

impl PickNow for Timestamp {
    fn pick_now(_: Instant, utc_now: Timestamp) -> Self {
        utc_now
    }
}

impl PickNow for SystemTime {
    fn pick_now(_: Instant, utc_now: Timestamp) -> Self {
        utc_now.into()
    }
}
