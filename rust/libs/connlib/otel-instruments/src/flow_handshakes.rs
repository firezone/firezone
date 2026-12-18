use std::{
    collections::{HashMap, hash_map::Entry},
    net::IpAddr,
};

use fast_random_state::FastRandomState;
use ip_packet::{IpPacket, TcpFlags};
use jiff::{SignedDuration, Timestamp};
use opentelemetry::{KeyValue, metrics::Histogram};
use smallvec::SmallVec;

/// Records how many times the host retransmitted the opening packet of a TCP or QUIC flow before its handshake completed.
///
/// A TCP flow opens with a SYN and completes with the host's first segment without SYN.
/// A QUIC flow opens with a client Initial and completes with a short-header packet or a long-header packet
/// addressed to a connection ID other than the original one (RFC 9000 section 7.2).
pub struct FlowHandshakes {
    histogram: Histogram<u64>,
    flows: HashMap<Key, Handshake, FastRandomState>,
}

const TIMEOUT: SignedDuration = SignedDuration::from_secs(30);
const MAX_TRACKED: usize = 1024;

/// Opening packets sent within this time of the previous one belong to the same flight, e.g. a ClientHello spanning two QUIC Initials.
const BURST: SignedDuration = SignedDuration::from_millis(50);

const QUIC_LONG_HEADER: u8 = 0x80;
const QUIC_V1: u32 = 0x0000_0001;
const QUIC_V2: u32 = 0x6b33_43cf;
const QUIC_MAX_CID_LEN: usize = 20;

impl FlowHandshakes {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self {
            histogram: crate::connlib_meter()
                .u64_histogram("connlib.network.flow.handshake.retransmits")
                .with_description(
                    "How many times the host retransmitted the opening packet of a flow before its handshake completed.",
                )
                .with_unit("{retransmit}")
                .with_boundaries(vec![0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 8.0, 10.0])
                .build(),
            flows: HashMap::default(),
        }
    }

    /// Handles a packet read from the TUN device.
    #[inline]
    pub fn handle_outbound(&mut self, packet: &IpPacket, now: Timestamp) {
        if self.flows.is_empty() && !may_open(packet) {
            return;
        }

        if let Some((key, retransmits)) = self.track_outbound(packet, now) {
            record(&self.histogram, key, retransmits, None);
        }
    }

    /// Records the handshakes that did not complete before the timeout.
    pub fn handle_timeout(&mut self, now: Timestamp) {
        for (key, handshake) in self
            .flows
            .extract_if(|_, handshake| now.duration_since(handshake.started) >= TIMEOUT)
        {
            record(&self.histogram, key, handshake.retransmits, Some("timeout"));
        }
    }

    #[inline(never)]
    fn track_outbound(&mut self, packet: &IpPacket, now: Timestamp) -> Option<(Key, u64)> {
        let (key, sent) = parse(packet)?;
        let is_full = self.flows.len() >= MAX_TRACKED;

        let mut entry = match self.flows.entry(key) {
            Entry::Vacant(_) if is_full => return None,
            Entry::Vacant(vacant) => {
                if let Sent::Opening { id } = sent {
                    vacant.insert(Handshake::new(id, now));
                }

                return None;
            }
            Entry::Occupied(entry) => entry,
        };
        let handshake = entry.get_mut();

        match sent {
            Sent::Opening { id } if id == handshake.id => {
                if now.duration_since(handshake.last_sent) >= BURST {
                    handshake.retransmits += 1;
                }
                handshake.last_sent = now;
            }
            Sent::Opening { id } if key.transport == Transport::Tcp => {
                *handshake = Handshake::new(id, now);
            }
            Sent::LongHeader { dcid } if dcid == handshake.id.as_slice() => {}
            Sent::Opening { .. } | Sent::LongHeader { .. } | Sent::Other => {
                return Some((key, entry.remove().retransmits));
            }
        }

        None
    }
}

#[inline(never)]
fn record(
    histogram: &Histogram<u64>,
    key: Key,
    retransmits: u64,
    error_type: Option<&'static str>,
) {
    let transport = match key.transport {
        Transport::Tcp => "tcp",
        Transport::Quic => "quic",
    };
    let network_type = if key.src.is_ipv4() { "ipv4" } else { "ipv6" };
    let network_transport = KeyValue::new("network.transport", transport);
    let network_type = KeyValue::new("network.type", network_type);
    let attributes: &[KeyValue] = match error_type {
        Some(error_type) => &[
            network_transport,
            network_type,
            KeyValue::new("error.type", error_type),
        ],
        None => &[network_transport, network_type],
    };

    histogram.record(retransmits, attributes);
}

/// Whether `packet` is a TCP SYN or a UDP datagram that looks like a QUIC long header.
#[inline]
fn may_open(packet: &IpPacket) -> bool {
    match packet.as_udp() {
        Some(udp) => udp
            .payload()
            .first()
            .is_some_and(|first| first & QUIC_LONG_HEADER != 0),
        None => packet
            .tcp_flags()
            .is_some_and(|flags| flags.contains(TcpFlags::SYN)),
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum Transport {
    Tcp,
    Quic,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct Key {
    transport: Transport,
    src: IpAddr,
    dst: IpAddr,
    src_port: u16,
    dst_port: u16,
}

struct Handshake {
    /// The ISN of the SYN or the original destination connection ID of the Initial.
    id: OpeningId,
    started: Timestamp,
    last_sent: Timestamp,
    retransmits: u64,
}

impl Handshake {
    fn new(id: OpeningId, now: Timestamp) -> Self {
        Self {
            id,
            started: now,
            last_sent: now,
            retransmits: 0,
        }
    }
}

type OpeningId = SmallVec<[u8; QUIC_MAX_CID_LEN]>;

enum Sent<'a> {
    /// A TCP SYN without ACK or a QUIC Initial.
    Opening { id: OpeningId },
    /// Any other QUIC long-header packet.
    LongHeader { dcid: &'a [u8] },
    /// Any other TCP segment or a QUIC short-header packet.
    Other,
}

fn parse(packet: &IpPacket) -> Option<(Key, Sent<'_>)> {
    let (transport, src_port, dst_port, sent) = match packet.as_udp() {
        Some(udp) => {
            let sent = parse_quic(udp.payload())?;

            (
                Transport::Quic,
                udp.source_port(),
                udp.destination_port(),
                sent,
            )
        }
        None => {
            let tcp = packet.as_tcp()?;
            let sent = if packet.tcp_flags()? & (TcpFlags::SYN | TcpFlags::ACK) == TcpFlags::SYN {
                Sent::Opening {
                    id: SmallVec::from_slice(&tcp.sequence_number().to_be_bytes()),
                }
            } else {
                Sent::Other
            };

            (
                Transport::Tcp,
                tcp.source_port(),
                tcp.destination_port(),
                sent,
            )
        }
    };
    let key = Key {
        transport,
        src: packet.source(),
        dst: packet.destination(),
        src_port,
        dst_port,
    };

    Some((key, sent))
}

/// Parses the header of a QUIC v1 or v2 packet (RFC 9000 section 17, RFC 9369) up to the destination connection ID.
///
/// The fixed bit is not checked because RFC 9287 allows greasing it.
fn parse_quic(payload: &[u8]) -> Option<Sent<'_>> {
    let (&first, rest) = payload.split_first()?;
    if first & QUIC_LONG_HEADER == 0 {
        return Some(Sent::Other);
    }
    let (version, rest) = rest.split_first_chunk::<4>()?;
    let initial = match u32::from_be_bytes(*version) {
        QUIC_V1 => 0,
        QUIC_V2 => 1,
        _ => return None,
    };
    let (&len, rest) = rest.split_first()?;
    let len = usize::from(len);
    if len > QUIC_MAX_CID_LEN {
        return None;
    }
    let dcid = rest.get(..len)?;

    if (first >> 4) & 0x03 == initial {
        Some(Sent::Opening {
            id: SmallVec::from_slice(dcid),
        })
    } else {
        Some(Sent::LongHeader { dcid })
    }
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use super::*;

    const CLIENT: Ipv4Addr = Ipv4Addr::new(100, 64, 0, 1);
    const SERVER: Ipv4Addr = Ipv4Addr::new(10, 0, 0, 1);
    const ORIGINAL: &[u8] = &[9; 8];
    const CHOSEN: &[u8] = &[5; 8];

    #[test]
    fn tcp_without_retransmit() {
        assert_eq!(run([(0, syn(1)), (10, ack())]), [0]);
    }

    #[test]
    fn tcp_with_two_retransmits() {
        assert_eq!(
            run([(0, syn(1)), (1000, syn(1)), (3000, syn(1)), (3010, ack())]),
            [2]
        );
    }

    #[test]
    fn tcp_syn_with_new_isn_starts_over() {
        assert_eq!(run([(0, syn(1)), (1000, syn(2)), (1010, ack())]), [0]);
    }

    #[test]
    fn quic_initials_within_burst_are_one_send() {
        let initial = || quic(0xc0, QUIC_V1, ORIGINAL);

        assert_eq!(
            run([(0, initial()), (1, initial()), (30, short_header())]),
            [0]
        );
    }

    #[test]
    fn quic_initial_after_burst_is_retransmit() {
        let initial = || quic(0xc0, QUIC_V1, ORIGINAL);

        assert_eq!(
            run([
                (0, initial()),
                (1, initial()),
                (300, initial()),
                (301, initial()),
                (320, quic(0xc0, QUIC_V1, CHOSEN)),
            ]),
            [1]
        );
    }

    #[test]
    fn quic_completes_with_new_dcid_or_short_header() {
        let v1_handshake = run([
            (0, quic(0xc0, QUIC_V1, ORIGINAL)),
            (30, quic(0xe0, QUIC_V1, CHOSEN)),
        ]);
        let v2_handshake = run([
            (0, quic(0xd0, QUIC_V2, ORIGINAL)),
            (30, quic(0xf0, QUIC_V2, CHOSEN)),
        ]);
        let short_header = run([(0, quic(0xc0, QUIC_V1, ORIGINAL)), (30, short_header())]);

        assert_eq!([v1_handshake, v2_handshake, short_header], [[0], [0], [0]]);
    }

    #[test]
    fn quic_0rtt_to_original_dcid_is_ignored() {
        assert_eq!(
            run([
                (0, quic(0xc0, QUIC_V1, ORIGINAL)),
                (1, quic(0xd0, QUIC_V1, ORIGINAL)),
                (500, quic(0xd0, QUIC_V1, ORIGINAL)),
                (510, short_header()),
            ]),
            [0]
        );
    }

    #[test]
    fn incomplete_handshake_times_out() {
        let mut handshakes = FlowHandshakes::new();
        handshakes.track_outbound(&syn(1), at(0));
        handshakes.track_outbound(&syn(1), at(1000));

        handshakes.handle_timeout(at(29_999));
        assert_eq!(handshakes.flows.len(), 1);
        handshakes.handle_timeout(at(30_000));
        assert!(handshakes.flows.is_empty());
    }

    #[test]
    fn unrelated_and_malformed_packets_are_ignored() {
        let mut too_long_cid = quic_payload(0xc0, QUIC_V1, ORIGINAL);
        too_long_cid[5] = 21;
        let truncated = &quic_payload(0xc0, QUIC_V1, ORIGINAL)[..10];
        let unknown_version = quic_payload(0xc0, 2, ORIGINAL);

        assert!(run([(0, ack()), (0, short_header())]).is_empty());
        for payload in [&too_long_cid[..], truncated, &unknown_version, &[]] {
            assert!(run([(0, udp(payload)), (1, short_header())]).is_empty());
        }

        let other_port = tcp(50001, 1, true);
        assert!(run([(0, syn(1)), (1, other_port)]).is_empty());
    }

    fn run<const N: usize>(packets: [(i64, IpPacket); N]) -> Vec<u64> {
        let mut handshakes = FlowHandshakes::new();

        packets
            .into_iter()
            .filter_map(|(millis, packet)| handshakes.track_outbound(&packet, at(millis)))
            .map(|(_, retransmits)| retransmits)
            .collect()
    }

    fn at(millis: i64) -> Timestamp {
        Timestamp::UNIX_EPOCH + SignedDuration::from_millis(millis)
    }

    fn syn(isn: u32) -> IpPacket {
        tcp(50000, isn, false)
    }

    fn ack() -> IpPacket {
        tcp(50000, 2, true)
    }

    fn tcp(port: u16, seq: u32, ack: bool) -> IpPacket {
        let flags = ip_packet::make::TcpFlags {
            syn: !ack,
            ack,
            rst: false,
        };

        ip_packet::make::tcp_packet_with_options(CLIENT, SERVER, port, 443, seq, flags, &[], &[])
            .expect("valid TCP packet")
    }

    fn quic(first: u8, version: u32, dcid: &[u8]) -> IpPacket {
        udp(&quic_payload(first, version, dcid))
    }

    fn short_header() -> IpPacket {
        udp(&[0x40, 5, 5, 5, 5, 5, 5, 5, 5])
    }

    fn udp(payload: &[u8]) -> IpPacket {
        ip_packet::make::udp_packet(CLIENT, SERVER, 50000, 443, payload).expect("valid UDP packet")
    }

    fn quic_payload(first: u8, version: u32, dcid: &[u8]) -> Vec<u8> {
        [
            &[first][..],
            &version.to_be_bytes(),
            &[dcid.len() as u8],
            dcid,
            &[4, 1, 2, 3, 4],
        ]
        .concat()
    }
}
