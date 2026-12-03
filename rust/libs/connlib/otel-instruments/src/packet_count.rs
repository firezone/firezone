use std::net::SocketAddr;

use opentelemetry::{KeyValue, metrics::Counter};
use packet_kind::Kind;

/// The IP version of a packet, recorded as the `network.type` attribute.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IpVersion {
    V4,
    V6,
}

impl IpVersion {
    /// Reads the IP version from the first nibble of a raw IP packet.
    pub fn of_packet(packet: &[u8]) -> Option<Self> {
        match packet.first()? >> 4 {
            4 => Some(Self::V4),
            6 => Some(Self::V6),
            _ => None,
        }
    }

    fn network_type(self) -> KeyValue {
        match self {
            Self::V4 => KeyValue::new("network.type", "ipv4"),
            Self::V6 => KeyValue::new("network.type", "ipv6"),
        }
    }
}

/// Counts IP packets read from or written to the TUN device by their IP version and adds them to
/// `counter` when dropped.
pub struct TunPacketCounts<'a> {
    counter: &'a Counter<u64>,
    direction: &'static str,
    ipv4: u64,
    ipv6: u64,
}

impl<'a> TunPacketCounts<'a> {
    pub fn receive(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, "receive")
    }

    pub fn transmit(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, "transmit")
    }

    fn new(counter: &'a Counter<u64>, direction: &'static str) -> Self {
        Self {
            counter,
            direction,
            ipv4: 0,
            ipv6: 0,
        }
    }

    /// Counts `num_packets` packets of the given IP version.
    pub fn record(&mut self, version: IpVersion, num_packets: usize) {
        match version {
            IpVersion::V4 => self.ipv4 += num_packets as u64,
            IpVersion::V6 => self.ipv6 += num_packets as u64,
        }
    }

    /// Counts `num_packets` packets of the IP version of the raw IP `packet`.
    pub fn record_raw(&mut self, packet: &[u8], num_packets: usize) {
        if let Some(version) = IpVersion::of_packet(packet) {
            self.record(version, num_packets);
        }
    }
}

impl Drop for TunPacketCounts<'_> {
    fn drop(&mut self) {
        for (count, version) in [(self.ipv4, IpVersion::V4), (self.ipv6, IpVersion::V6)] {
            if count == 0 {
                continue;
            }

            self.counter.add(
                count,
                &[
                    version.network_type(),
                    KeyValue::new("network.io.direction", self.direction),
                ],
            );
        }
    }
}

/// Counts UDP packets by their [`Kind`] and IP version and adds them to `counter` when dropped.
pub struct UdpPacketCounts<'a> {
    counter: &'a Counter<u64>,
    direction: &'static str,
    counts: [[u64; 2]; Kind::ALL.len()],
}

impl<'a> UdpPacketCounts<'a> {
    pub fn receive(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, "receive")
    }

    pub fn transmit(counter: &'a Counter<u64>) -> Self {
        Self::new(counter, "transmit")
    }

    fn new(counter: &'a Counter<u64>, direction: &'static str) -> Self {
        Self {
            counter,
            direction,
            counts: [[0; 2]; Kind::ALL.len()],
        }
    }

    pub fn record(&mut self, peer: SocketAddr, packet: &[u8]) {
        self.counts[packet_kind::classify(packet) as usize][usize::from(peer.is_ipv6())] += 1;
    }

    /// Forgets the packets recorded so far.
    pub fn discard(&mut self) {
        self.counts = [[0; 2]; Kind::ALL.len()];
    }
}

impl Drop for UdpPacketCounts<'_> {
    fn drop(&mut self) {
        for (kind, [ipv4, ipv6]) in Kind::ALL.into_iter().zip(self.counts) {
            for (count, version) in [(ipv4, IpVersion::V4), (ipv6, IpVersion::V6)] {
                if count == 0 {
                    continue;
                }

                self.counter.add(
                    count,
                    &[
                        KeyValue::new("network.protocol.name", kind.as_str()),
                        KeyValue::new("network.transport", "udp"),
                        version.network_type(),
                        KeyValue::new("network.io.direction", self.direction),
                    ],
                );
            }
        }
    }
}
