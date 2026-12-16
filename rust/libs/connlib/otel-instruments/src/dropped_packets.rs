use std::{
    fmt, io,
    net::{IpAddr, SocketAddr},
};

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
pub struct DroppedPackets {
    counter: Counter<u64>,
}

impl DroppedPackets {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self {
            counter: crate::connlib_meter()
                .u64_counter("connlib.network.packet.dropped")
                .with_description("Number of packets that were dropped or discarded")
                .with_unit("{packet}")
                .build(),
        }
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
        let mut attributes = SmallVec::<[KeyValue; 6]>::new();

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

        self.counter.add(num_packets, &attributes);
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
        let Classification {
            reason,
            destination,
            error_code,
        } = classify(error);

        let mut extra = SmallVec::<[KeyValue; 3]>::new();

        if let Some(code) = error_code {
            extra.push(KeyValue::new("error.code", code as i64));
        }

        // Packets on a UDP socket are labelled with the socket's transport instead.
        if let (Interface::Tun, Some(Destination { transport, port })) = (interface, destination) {
            extra.push(KeyValue::new("network.transport", transport));

            if let Some(port) = port {
                extra.push(KeyValue::new("server.port", server_port(port)));
            }
        }

        self.record(interface, direction, reason, num_packets as u64, extra);
    }
}

fn classify(error: &anyhow::Error) -> Classification {
    let dropped = error.any_downcast_ref::<DroppedPacket>();
    let io_error = error.any_downcast_ref::<io::Error>();

    let reason = dropped
        .map(|p| p.reason)
        .or(io_error.map(io_drop_reason))
        .unwrap_or(DropReason::Unclassified);

    Classification {
        reason,
        destination: dropped.map(DroppedPacket::server),
        error_code: io_error.and_then(io::Error::raw_os_error),
    }
}

fn io_drop_reason(error: &io::Error) -> DropReason {
    if error.kind() == io::ErrorKind::StorageFull {
        DropReason::QueueFull
    } else {
        DropReason::IoError
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Classification {
    reason: DropReason,
    destination: Option<Destination>,
    error_code: Option<i32>,
}

/// A packet that was dropped, recorded by [`DroppedPackets::record_error`] when found in an error's chain.
#[derive(Debug)]
pub struct DroppedPacket {
    src: Endpoint,
    dst: Endpoint,
    transport: Transport,
    kind: Option<packet_kind::Kind>,
    reason: DropReason,
}

impl DroppedPacket {
    /// `ports` are the source and destination port, if the transport has them.
    pub fn new(
        transport: Transport,
        src: IpAddr,
        dst: IpAddr,
        ports: Option<(u16, u16)>,
        reason: DropReason,
    ) -> Self {
        let (src, dst) = match ports {
            Some((src_port, dst_port)) => (
                Endpoint::Socket(SocketAddr::new(src, src_port)),
                Endpoint::Socket(SocketAddr::new(dst, dst_port)),
            ),
            None => (Endpoint::Ip(src), Endpoint::Ip(dst)),
        };

        Self {
            src,
            dst,
            transport,
            kind: None,
            reason,
        }
    }

    /// A UDP datagram of `kind` received from `from` on `local`.
    pub fn udp_datagram(
        from: SocketAddr,
        local: SocketAddr,
        kind: packet_kind::Kind,
        reason: DropReason,
    ) -> Self {
        Self {
            src: Endpoint::Socket(from),
            dst: Endpoint::Socket(local),
            transport: Transport::Udp,
            kind: Some(kind),
            reason,
        }
    }

    pub fn reason(&self) -> DropReason {
        self.reason
    }

    pub fn source(&self) -> impl fmt::Display {
        self.src
    }

    pub fn destination(&self) -> impl fmt::Display {
        self.dst
    }

    pub fn proto(&self) -> &'static str {
        self.transport.into()
    }

    fn server(&self) -> Destination {
        let port = match self.dst {
            Endpoint::Socket(socket) => Some(socket.port()),
            Endpoint::Ip(_) => None,
        };

        Destination {
            transport: self.transport,
            port,
        }
    }
}

impl fmt::Display for DroppedPacket {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.kind {
            Some(kind) => write!(f, "Dropped {kind} packet: {}", self.reason),
            None => write!(f, "Dropped packet: {}", self.reason),
        }
    }
}

impl std::error::Error for DroppedPacket {}

#[derive(Debug, derive_more::Display, Clone, Copy)]
enum Endpoint {
    #[display("{_0}")]
    Ip(IpAddr),
    #[display("{_0}")]
    Socket(SocketAddr),
}

/// Why a packet was dropped.
///
/// Recorded as the `error.type` of `connlib.network.packet.dropped`.
#[derive(Debug, derive_more::Display, strum::IntoStaticStr, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    #[display("Not allowed")]
    NotAllowed,
    #[display("Expired NAT session")]
    ExpiredNatSession,
    #[display("NAT table full")]
    NatTableFull,
    #[display("NAT ports exhausted")]
    NatPortsExhausted,
    #[display("Not a Firezone peer")]
    NotAPeer,
    #[display("No peer state")]
    NoPeerState,
    #[display("No connection")]
    NotConnected,
    #[display("OutboundIcmpError")]
    OutboundIcmpError,
    #[display("Packet source IP does not match TUN device")]
    NotTunnelSourceIp,
    #[display("Packet destination IP is TUN device")]
    PacketToSelf,
    #[display("Unknown resource")]
    UnknownResource,
    #[display("Unhandled packet to DNS sentinel")]
    UnhandledDnsSentinel,
    #[display("Malformed DNS query")]
    MalformedDnsQuery,
    #[display("Routing loop")]
    RoutingLoop,
    #[display("Not a client IP")]
    NotClientIp,
    #[display("Unknown connection")]
    UnknownConnection,
    #[display("Failed to decapsulate")]
    DecapsulationFailed,
    #[display("Queue full")]
    QueueFull,
    #[display("Buffer full")]
    BufferFull,
    #[display("I/O error")]
    IoError,
    #[display("Destination unreachable")]
    DestinationUnreachable,
    #[display("Unclassified")]
    Unclassified,
}

/// The L4 protocol and destination port of a dropped packet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Destination {
    transport: Transport,
    port: Option<u16>,
}

/// The port is chosen by the sender, so only well-known ones are recorded to bound the cardinality.
fn server_port(port: u16) -> &'static str {
    match port {
        22 => "22",
        53 => "53",
        80 => "80",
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
    fn reads_reason_and_destination_of_dropped_packet() {
        let error = anyhow::anyhow!("boom")
            .context(DroppedPacket::new(
                Transport::Tcp,
                IpAddr::from([100, 64, 0, 1]),
                IpAddr::from([10, 0, 0, 1]),
                Some((50000, 443)),
                DropReason::NotAllowed,
            ))
            .context("Failed to handle packet");

        assert_eq!(
            classify(&error),
            Classification {
                reason: DropReason::NotAllowed,
                destination: Some(Destination {
                    transport: Transport::Tcp,
                    port: Some(443),
                }),
                error_code: None,
            }
        );
    }

    #[test]
    fn reads_wrapped_io_error() {
        let error = anyhow::Error::from(io::Error::from(io::ErrorKind::StorageFull));

        assert_eq!(classify(&error).reason, DropReason::QueueFull);
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(classify(&error).reason, DropReason::Unclassified);
    }
}
