use opentelemetry::{KeyValue, metrics::Counter};

use crate::DropReason;

/// Counts the received packets that were dropped, by [`DropReason`].
pub struct DroppedPackets(Counter<u64>);

impl DroppedPackets {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self(crate::network_packet_dropped())
    }

    #[cold]
    #[inline(never)]
    pub fn record(&self, error: &anyhow::Error, num_packets: usize) {
        self.0.add(
            num_packets as u64,
            &[
                KeyValue::new("error.type", DropReason::of(error)),
                KeyValue::new("network.io.direction", "receive"),
            ],
        );
    }
}
