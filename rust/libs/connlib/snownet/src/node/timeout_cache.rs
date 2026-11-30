use jiff::Timestamp;
use std::ops::ControlFlow;

#[derive(Debug, Default)]
pub struct TimeoutCache {
    inner: Option<Timestamp>,
}

impl TimeoutCache {
    pub fn update(&mut self, value: impl Into<Option<Timestamp>>) -> Option<Timestamp> {
        self.inner = value.into();

        self.inner
    }

    pub fn check(&mut self, now: Timestamp) -> ControlFlow<()> {
        let Some(timeout) = self.inner else {
            return ControlFlow::Break(());
        };

        if timeout > now {
            return ControlFlow::Break(());
        }

        self.inner = None;

        ControlFlow::Continue(())
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[test]
    fn check_returns_break_if_deadline_not_reached() {
        let mut cache = TimeoutCache::default();
        let now = Timestamp::constant(1_700_000_000, 0);

        cache.update(now + Duration::from_secs(1));

        assert_eq!(cache.check(now), ControlFlow::Break(()));
    }

    #[test]
    fn check_returns_continue_if_deadline_reached() {
        let mut cache = TimeoutCache::default();
        let now = Timestamp::constant(1_700_000_000, 0);

        cache.update(now + Duration::from_secs(1));

        assert_eq!(
            cache.check(now + Duration::from_secs(1)),
            ControlFlow::Continue(())
        );
        assert_eq!(
            cache.check(now + Duration::from_secs(1)),
            ControlFlow::Break(()),
            "subsequent check should return `Break`"
        );
    }

    #[test]
    fn empty_cache_returns_break() {
        let mut cache = TimeoutCache::default();
        let now = Timestamp::constant(1_700_000_000, 0);

        assert_eq!(cache.check(now), ControlFlow::Break(()));
    }
}
