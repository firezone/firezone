use std::net::SocketAddr;

use anyhow::ErrorExt as _;
use ip_packet::{IpPacket, IpVersion};
use opentelemetry::{KeyValue, metrics::Counter};
use tunnel_proto::UnroutablePacket;
use tunnel_proto::packet_kind::{self, Kind};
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

/// Counts UDP packets by their [`Kind`] and IP version and adds them to `counter` when dropped.
pub(crate) struct UdpPacketCounts<'a> {
    counter: &'a Counter<u64>,
    direction: KeyValue,
    counts: [[u64; 2]; Kind::ALL.len()],
}

impl<'a> UdpPacketCounts<'a> {
    pub(crate) fn receive(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, otel::attr::network_io_direction_receive())
    }

    pub(crate) fn transmit(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, otel::attr::network_io_direction_transmit())
    }

    fn new(counter: &'a Counter<u64>, direction: KeyValue) -> Self {
        Self {
            counter,
            direction,
            counts: [[0; 2]; Kind::ALL.len()],
        }
    }

    pub(crate) fn record(&mut self, peer: SocketAddr, packet: &[u8]) {
        self.counts[packet_kind::classify(packet) as usize][usize::from(peer.is_ipv6())] += 1;
    }

    /// Forgets the packets recorded so far.
    pub(crate) fn discard(&mut self) {
        self.counts = [[0; 2]; Kind::ALL.len()];
    }
}

impl Drop for UdpPacketCounts<'_> {
    fn drop(&mut self) {
        for (kind, [ipv4, ipv6]) in Kind::ALL.into_iter().zip(self.counts) {
            let protocol = otel::attr::network_protocol_name(kind);

            for (count, network_type) in [
                (ipv4, otel::attr::network_type_ipv4()),
                (ipv6, otel::attr::network_type_ipv6()),
            ] {
                if count == 0 {
                    continue;
                }

                self.counter.add(
                    count,
                    &[
                        protocol.clone(),
                        otel::attr::network_transport_udp(),
                        network_type,
                        self.direction.clone(),
                    ],
                );
            }
        }
    }
}

pub(crate) fn ip_version(packet: &IpPacket) -> otel_instruments::IpVersion {
    match packet.version() {
        IpVersion::V4 => otel_instruments::IpVersion::V4,
        IpVersion::V6 => otel_instruments::IpVersion::V6,
    }
}
