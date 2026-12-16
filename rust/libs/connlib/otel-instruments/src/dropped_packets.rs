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
                .u64_counter("connlib.network.packet.dropped")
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
        if let DropReason::UnhandledDnsSentinel { transport, port } = reason {
            attributes.push(KeyValue::new("network.transport", transport));
            if let Some(port) = port {
                attributes.push(KeyValue::new("server.port", dns_server_port(port)));
            }
        }
        attributes.extend(extra);

        self.0.add(num_packets, &attributes);
    }

    #[cold]
    #[inline(never)]
    pub fn record_error(
        &self,
        interface: Interface,
        direction: Direction,
        error: &impl DropError,
        num_packets: usize,
    ) {
        let io_error = error.io_error();
        let reason = error
            .drop_reason()
            .or(io_error.map(|e| {
                if e.kind() == io::ErrorKind::StorageFull {
                    DropReason::QueueFull
                } else {
                    DropReason::IoError
                }
            }))
            .unwrap_or(DropReason::Unclassified);

        match io_error.and_then(io::Error::raw_os_error) {
            Some(code) => self.record(
                interface,
                direction,
                reason,
                num_packets as u64,
                [KeyValue::new("error.code", code as i64)],
            ),
            None => self.record(interface, direction, reason, num_packets as u64, []),
        }
    }
}

/// An error that caused packets to be dropped.
pub trait DropError {
    /// The [`DropReason`] attached to the error, if any.
    fn drop_reason(&self) -> Option<DropReason>;

    /// The first [`io::Error`] in the error's chain, if any.
    fn io_error(&self) -> Option<&io::Error>;
}

impl DropError for anyhow::Error {
    fn drop_reason(&self) -> Option<DropReason> {
        self.any_downcast_ref::<DropReason>().copied()
    }

    fn io_error(&self) -> Option<&io::Error> {
        self.any_downcast_ref::<io::Error>()
    }
}

impl DropError for io::Error {
    fn drop_reason(&self) -> Option<DropReason> {
        None
    }

    fn io_error(&self) -> Option<&io::Error> {
        Some(self)
    }
}

/// Why a packet was dropped.
///
/// Recorded as the `error.type` of `connlib.network.packet.dropped`.
#[derive(Debug, thiserror::Error, strum::IntoStaticStr, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    #[error("Not allowed")]
    NotAllowed,
    #[error("Expired NAT session")]
    ExpiredNatSession,
    #[error("NAT table full")]
    NatTableFull,
    #[error("NAT ports exhausted")]
    NatPortsExhausted,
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
    #[error("Unhandled packet to DNS sentinel")]
    UnhandledDnsSentinel {
        transport: Transport,
        port: Option<u16>,
    },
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
    #[error("I/O error")]
    IoError,
    #[error("Destination unreachable")]
    DestinationUnreachable,
    #[error("Unclassified")]
    Unclassified,
}

/// Ports a DNS resolver may be contacted on: DNS, DoH and DoT / DoQ.
///
/// The port is chosen by the sender, so all others share one value to bound the cardinality.
fn dns_server_port(port: u16) -> &'static str {
    match port {
        53 => "53",
        443 => "443",
        853 => "853",
        _ => "_OTHER",
    }
}

/// The L4 protocol of a dropped packet.
#[derive(Debug, strum::IntoStaticStr, Clone, Copy, PartialEq, Eq)]
#[strum(serialize_all = "lowercase")]
pub enum Transport {
    Tcp,
    Udp,
    Icmp,
    Other,
}

impl From<Transport> for opentelemetry::Value {
    fn from(value: Transport) -> Self {
        opentelemetry::Value::from(<&'static str>::from(value))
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

        assert_eq!(error.drop_reason(), Some(DropReason::NotAllowed));
    }

    #[test]
    fn reads_reason_below_further_context() {
        let error = anyhow::anyhow!("boom")
            .context(DropReason::QueueFull)
            .context("Failed to handle packet");

        assert_eq!(error.drop_reason(), Some(DropReason::QueueFull));
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(error.drop_reason(), None);
    }
}
