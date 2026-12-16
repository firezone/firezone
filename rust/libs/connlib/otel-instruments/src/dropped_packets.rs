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
pub struct DroppedPackets {
    counter: Counter<u64>,
    downcasts: Vec<Downcast>,
}

type Downcast = for<'a> fn(&'a anyhow::Error) -> Option<&'a dyn DropError>;

impl DroppedPackets {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self {
            counter: crate::connlib_meter()
                .u64_counter("connlib.network.packet.dropped")
                .with_description("Number of packets that were dropped or discarded")
                .with_unit("{packet}")
                .build(),
            downcasts: Vec::new(),
        }
    }

    /// Reads the [`DropError`] from errors of type `T` in an [`anyhow::Error`], including where `T` was added as context.
    pub fn with_drop_error<T>(mut self) -> Self
    where
        T: DropError + std::error::Error + Send + Sync + 'static,
    {
        self.downcasts.push(downcast::<T>);

        self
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
    pub fn record_error<E>(
        &self,
        interface: Interface,
        direction: Direction,
        error: &E,
        num_packets: usize,
    ) where
        E: RecordableError,
    {
        let classification = match error.as_error() {
            sealed::ErrorRef::Anyhow(e) => self.classify(e),
            sealed::ErrorRef::Io(e) => Classification {
                reason: io_drop_reason(e),
                destination: None,
                error_code: e.raw_os_error(),
            },
        };

        self.record_classified(interface, direction, classification, num_packets);
    }

    fn record_classified(
        &self,
        interface: Interface,
        direction: Direction,
        classification: Classification,
        num_packets: usize,
    ) {
        let Classification {
            reason,
            destination,
            error_code,
        } = classification;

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

    fn classify(&self, error: &anyhow::Error) -> Classification {
        let dropped = self
            .downcasts
            .iter()
            .find_map(|downcast| downcast(error))
            .or_else(|| downcast::<DropReason>(error));
        let io_error = error.any_downcast_ref::<io::Error>();

        let reason = dropped
            .map(|e| e.drop_reason())
            .or(io_error.map(io_drop_reason))
            .unwrap_or(DropReason::Unclassified);

        Classification {
            reason,
            destination: dropped.and_then(|e| e.destination()),
            error_code: io_error.and_then(io::Error::raw_os_error),
        }
    }
}

fn downcast<T>(error: &anyhow::Error) -> Option<&dyn DropError>
where
    T: DropError + std::error::Error + Send + Sync + 'static,
{
    error.any_downcast_ref::<T>().map(|e| e as &dyn DropError)
}

/// An error type that [`DroppedPackets::record_error`] can classify.
pub trait RecordableError: sealed::Sealed {}

impl RecordableError for anyhow::Error {}
impl RecordableError for io::Error {}

mod sealed {
    pub enum ErrorRef<'a> {
        Anyhow(&'a anyhow::Error),
        Io(&'a std::io::Error),
    }

    pub trait Sealed {
        fn as_error(&self) -> ErrorRef<'_>;
    }

    impl Sealed for anyhow::Error {
        fn as_error(&self) -> ErrorRef<'_> {
            ErrorRef::Anyhow(self)
        }
    }

    impl Sealed for std::io::Error {
        fn as_error(&self) -> ErrorRef<'_> {
            ErrorRef::Io(self)
        }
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

/// An error that says why packets were dropped.
///
/// Register types implementing it with [`DroppedPackets::with_drop_error`].
pub trait DropError {
    fn drop_reason(&self) -> DropReason;

    /// The L4 protocol and destination port of the dropped packet, if known.
    fn destination(&self) -> Option<Destination> {
        None
    }
}

impl DropError for DropReason {
    fn drop_reason(&self) -> DropReason {
        *self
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
    UnhandledDnsSentinel,
    #[error("Malformed DNS query")]
    MalformedDnsQuery,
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

/// The L4 protocol and destination port of a dropped packet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Destination {
    pub transport: Transport,
    pub port: Option<u16>,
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
    fn reads_tagged_reason() {
        let error = anyhow::anyhow!("boom").context(DropReason::NotAllowed);

        assert_eq!(
            DroppedPackets::new().classify(&error).reason,
            DropReason::NotAllowed
        );
    }

    #[test]
    fn reads_reason_below_further_context() {
        let error = anyhow::anyhow!("boom")
            .context(DropReason::QueueFull)
            .context("Failed to handle packet");

        assert_eq!(
            DroppedPackets::new().classify(&error).reason,
            DropReason::QueueFull
        );
    }

    #[test]
    fn reads_reason_and_destination_of_registered_context() {
        let dropped_packets = DroppedPackets::new().with_drop_error::<TestDrop>();
        let error = anyhow::anyhow!("boom")
            .context(TestDrop)
            .context("Failed to handle packet");

        assert_eq!(
            dropped_packets.classify(&error),
            Classification {
                reason: DropReason::NotAllowed,
                destination: Some(TEST_DESTINATION),
                error_code: None,
            }
        );
    }

    #[test]
    fn ignores_unregistered_context() {
        let dropped_packets = DroppedPackets::new();
        let error = anyhow::anyhow!("boom").context(TestDrop);

        assert_eq!(
            dropped_packets.classify(&error),
            Classification {
                reason: DropReason::Unclassified,
                destination: None,
                error_code: None,
            }
        );
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(
            DroppedPackets::new().classify(&error).reason,
            DropReason::Unclassified
        );
    }

    const TEST_DESTINATION: Destination = Destination {
        transport: Transport::Tcp,
        port: Some(443),
    };

    #[derive(Debug, thiserror::Error)]
    #[error("Test drop")]
    struct TestDrop;

    impl DropError for TestDrop {
        fn drop_reason(&self) -> DropReason {
            DropReason::NotAllowed
        }

        fn destination(&self) -> Option<Destination> {
            Some(TEST_DESTINATION)
        }
    }
}
