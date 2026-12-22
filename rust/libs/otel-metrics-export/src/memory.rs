use std::time::Duration;

use otel_instruments::Histogram;

const SAMPLE_INTERVAL: Duration = Duration::from_secs(10);

/// Samples the process' memory usage at most every [`SAMPLE_INTERVAL`].
///
/// It has no timer of its own because that would wake up an otherwise idle device.
/// Memory only grows while we are doing work, so sampling whenever we are awake still captures the peaks.
pub struct MemorySampler {
    memory_usage: Histogram<u64>,
    next_sample: jiff::Timestamp,
}

impl MemorySampler {
    pub fn new(now: jiff::Timestamp) -> Self {
        Self {
            memory_usage: otel_instruments::process_memory_usage(),
            next_sample: now,
        }
    }

    /// Takes a sample if one is due.
    pub fn handle_wakeup(&mut self, now: jiff::Timestamp) {
        if !self.is_due(now) {
            return;
        }

        match process_memory::usage() {
            Ok(bytes) => self.memory_usage.record(bytes, &[]),
            Err(e) => tracing::debug!("Failed to read memory usage: {e:#}"),
        }
    }

    fn is_due(&mut self, now: jiff::Timestamp) -> bool {
        if now < self.next_sample {
            return false;
        }

        self.next_sample = now + SAMPLE_INTERVAL;

        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn samples_at_most_once_per_interval() {
        let start = jiff::Timestamp::UNIX_EPOCH;
        let mut sampler = MemorySampler::new(start);

        assert!(sampler.is_due(start));
        assert!(!sampler.is_due(start + SAMPLE_INTERVAL / 2));
        assert!(sampler.is_due(start + SAMPLE_INTERVAL * 3));
        assert!(!sampler.is_due(start + SAMPLE_INTERVAL * 3));
    }
}
