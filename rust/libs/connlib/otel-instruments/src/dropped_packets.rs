use std::{io, net::SocketAddr};

use anyhow::ErrorExt as _;
use opentelemetry::{KeyValue, metrics::Counter};
use smallvec::SmallVec;

/// Where a dropped packet was read from or about to be written to.
#[derive(Debug, Clone, Copy)]
pub enum Interface {
    Tun,
    Udp(SocketAddr),
    /// An in-memory buffer.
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
                .with_description("Number of packets that were dropped or discarded")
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
        extra: impl IntoIterator<Item = KeyValue>,
    ) {
        let mut attributes = SmallVec::<[KeyValue; 5]>::new();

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
        attributes.extend(extra);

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
            [],
        );
    }

    /// Records packets that failed to be written to the TUN device.
    ///
    /// A full device queue surfaces as [`io::ErrorKind::StorageFull`] and is recorded as back-pressure rather than a failure.
    #[cold]
    #[inline(never)]
    pub fn record_tun_write_failure(&self, error: &io::Error, num_packets: u64) {
        let reason = if error.kind() == io::ErrorKind::StorageFull {
            DropReason::QueueFull
        } else {
            DropReason::TunWriteFailed
        };

        self.record(
            Interface::Tun,
            Direction::Transmit,
            reason,
            num_packets,
            error
                .raw_os_error()
                .map(|code| KeyValue::new("error.code", code as i64)),
        );
    }
}

/// Why a packet was dropped.
///
/// Recorded as the `error.type` of `connlib.network.dropped`.
#[derive(Debug, thiserror::Error, strum::IntoStaticStr, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    #[error("Not allowed")]
    NotAllowed,
    #[error("Expired NAT session")]
    ExpiredNatSession,
    #[error("Not a Firezone peer")]
    NotAPeer,
    #[error("No peer state")]
    NoPeerState,
    #[error("No connection")]
    NotConnected,
    #[error("OutboundIcmpError")]
    OutboundIcmpError,
    #[error("Packet source IP does not match TUN device")]
    NotTunnelSourceIp,
    #[error("Packet destination IP is TUN device")]
    PacketToSelf,
    #[error("Unknown resource")]
    UnknownResource,
    #[error("Routing loop")]
    RoutingLoop,
    #[error("Not a client IP")]
    NotClientIp,
    #[error("Unknown connection")]
    UnknownConnection,
    #[error("Failed to decapsulate")]
    DecapsulationFailed,
    #[error("Queue full")]
    QueueFull,
    #[error("Buffer full")]
    BufferFull,
    #[error("TUN write failed")]
    TunWriteFailed,
    #[error("Destination unreachable")]
    DestinationUnreachable,
    #[error("Unclassified")]
    Unclassified,
}

impl DropReason {
    /// The reason attached anywhere in `error`'s chain, or [`DropReason::Unclassified`].
    pub fn of(error: &anyhow::Error) -> Self {
        error
            .any_downcast_ref::<DropReason>()
            .copied()
            .unwrap_or(DropReason::Unclassified)
    }
}

impl From<DropReason> for opentelemetry::Value {
    fn from(value: DropReason) -> Self {
        opentelemetry::Value::from(<&'static str>::from(value))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_tagged_reason() {
        let error = anyhow::anyhow!("boom").context(DropReason::NotAllowed);

        assert_eq!(DropReason::of(&error), DropReason::NotAllowed);
    }

    #[test]
    fn reads_reason_below_further_context() {
        let error = anyhow::anyhow!("boom")
            .context(DropReason::QueueFull)
            .context("Failed to handle packet");

        assert_eq!(DropReason::of(&error), DropReason::QueueFull);
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(DropReason::of(&error), DropReason::Unclassified);
    }
}
