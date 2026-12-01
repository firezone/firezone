use std::net::SocketAddr;

use opentelemetry::{KeyValue, metrics::Counter};

use crate::DropReason;

/// Where a dropped packet was read from or about to be written to.
#[derive(Debug, Clone, Copy)]
pub enum Interface {
    Tun,
    Udp(SocketAddr),
    /// An in-memory buffer, named by `system.buffer.pool.name`.
    Buffer(&'static str),
}

#[derive(Debug, Clone, Copy)]
pub enum Direction {
    Receive,
    Transmit,
}

/// Counts the packets that were dropped, by [`DropReason`].
pub struct DroppedPackets(Counter<u64>);

impl DroppedPackets {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self(
            crate::connlib_meter()
                .u64_counter("connlib.network.dropped")
                .with_description("Count of packets that are dropped or discarded")
                .with_unit("{packet}")
                .build(),
        )
    }

    #[cold]
    #[inline(never)]
    pub fn record(
        &self,
        interface: Interface,
        direction: Direction,
        reason: DropReason,
        num_packets: u64,
        extra: &[KeyValue],
    ) {
        let mut attributes = Vec::with_capacity(4 + extra.len());

        match interface {
            Interface::Tun => attributes.push(KeyValue::new("system.device", "tun")),
            Interface::Udp(addr) => {
                attributes.push(KeyValue::new("network.transport", "udp"));
                attributes.push(KeyValue::new(
                    "network.type",
                    if addr.is_ipv4() { "ipv4" } else { "ipv6" },
                ));
            }
            Interface::Buffer(name) => {
                attributes.push(KeyValue::new("system.buffer.pool.name", name))
            }
        }
        attributes.push(KeyValue::new(
            "network.io.direction",
            match direction {
                Direction::Receive => "receive",
                Direction::Transmit => "transmit",
            },
        ));
        attributes.push(KeyValue::new("error.type", reason));
        attributes.extend_from_slice(extra);

        self.0.add(num_packets, &attributes);
    }

    #[cold]
    #[inline(never)]
    pub fn record_error(
        &self,
        interface: Interface,
        direction: Direction,
        error: &anyhow::Error,
        num_packets: usize,
    ) {
        self.record(
            interface,
            direction,
            DropReason::of(error),
            num_packets as u64,
            &[],
        );
    }
}
