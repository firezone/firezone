use anyhow::ErrorExt as _;
use ip_packet::{IpPacket, IpVersion};
use opentelemetry::metrics::Counter;
use tunnel_proto::UnroutablePacket;
use tunnel_proto::unroutable_packet::RoutingError;

use crate::otel;

/// Counts the packets read from the TUN device that could not be routed.
pub(crate) struct DroppedTunPackets(Counter<u64>);

impl DroppedTunPackets {
    pub(crate) fn new() -> Self {
        Self(otel_instruments::network_packet_dropped())
    }

    /// Counts `num_packets` that failed with `error`, by the reason they were unroutable.
    #[cold]
    #[inline(never)]
    pub(crate) fn record(&self, error: &anyhow::Error, num_packets: usize) {
        let routing_error = error
            .any_downcast_ref::<UnroutablePacket>()
            .map(|e| e.reason())
            .unwrap_or(RoutingError::Other);

        // TODO: Include more attributes here like IPv4/IPv6?
        self.0.add(
            num_packets as u64,
            &[
                otel::attr::error_type(routing_error),
                otel::attr::network_io_direction_receive(),
            ],
        );
    }
}

pub(crate) fn ip_version(packet: &IpPacket) -> otel_instruments::IpVersion {
    match packet.version() {
        IpVersion::V4 => otel_instruments::IpVersion::V4,
        IpVersion::V6 => otel_instruments::IpVersion::V6,
    }
}
