use std::{
    collections::{HashMap, hash_map::Entry},
    net::IpAddr,
};

use ip_packet::{IpPacket, TcpFlags};
use jiff::{SignedDuration, Timestamp};
use opentelemetry::{KeyValue, metrics::Histogram};
use smallvec::SmallVec;

/// Records how long the TCP and QUIC handshakes of forwarded flows take, from forwarding the initiator's first packet until the responder answers or a timeout.
///
/// For TCP (`network.transport=tcp`), a handshake starts with the SYN and completes with the SYN-ACK or RST.
/// For QUIC (`network.transport=quic`), it starts with the client's first Initial and completes with the server's first Initial, Retry or Version Negotiation packet.
///
/// Successful handshakes carry no `error.type`; those answered with an RST carry `error.type=reset`, those answered with a Version Negotiation carry
/// `error.type=version_negotiation`, and those without an answer before the timeout carry `error.type=timeout` and record the timeout itself.
pub struct FlowHandshakes {
    histogram: Histogram<f64>,
    in_flight: InFlight,
}

const TIMEOUT: SignedDuration = SignedDuration::from_secs(30);
const MAX_IN_FLIGHT: usize = 1024;

const QUIC_V1: u32 = 0x0000_0001;
const QUIC_V2: u32 = 0x6b33_43cf;
const QUIC_MAX_CID_LEN: usize = 20;

impl FlowHandshakes {
    #[expect(clippy::new_without_default)]
    pub fn new() -> Self {
        Self {
            histogram: crate::connlib_meter()
                .f64_histogram("connlib.network.flow.handshake.duration")
                .with_description(
                    "Time from forwarding the first packet of a flow's handshake until the responder answers or a timeout.",
                )
                .with_unit("s")
                .with_boundaries(vec![
                    0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5,
                    5.0, 10.0, 30.0,
                ])
                .build(),
            in_flight: InFlight::default(),
        }
    }

    /// Handles a packet travelling from the initiator to the responder.
    pub fn handle_outbound(&mut self, packet: &IpPacket, now: Timestamp) {
        self.in_flight.start(packet, now);
    }

    /// Handles a packet travelling from the responder to the initiator.
    pub fn handle_inbound(&mut self, packet: &IpPacket, now: Timestamp) {
        let Some(handshake) = self.in_flight.complete(packet, now) else {
            return;
        };

        record(&self.histogram, handshake);
    }

    /// Records the handshakes that got no answer before the timeout.
    pub fn handle_timeout(&mut self, now: Timestamp) {
        for handshake in self.in_flight.expire(now) {
            record(&self.histogram, handshake);
        }
    }
}

fn record(histogram: &Histogram<f64>, handshake: Handshake) {
    let network_transport = KeyValue::new("network.transport", handshake.transport.as_str());
    let network_type = KeyValue::new("network.type", handshake.network_type);
    let seconds = handshake.duration.as_secs_f64().max(0.0);

    match handshake.error_type {
        None => histogram.record(seconds, &[network_transport, network_type]),
        Some(error_type) => histogram.record(
            seconds,
            &[
                network_transport,
                network_type,
                KeyValue::new("error.type", error_type),
            ],
        ),
    }
}

#[derive(Debug, PartialEq)]
struct Handshake {
    transport: Transport,
    duration: SignedDuration,
    error_type: Option<&'static str>,
    network_type: &'static str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Transport {
    Tcp,
    Quic,
}

impl Transport {
    fn as_str(&self) -> &'static str {
        match self {
            Transport::Tcp => "tcp",
            Transport::Quic => "quic",
        }
    }
}

/// Identifies a handshake in the direction of its initiator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct Key {
    transport: Transport,
    src: IpAddr,
    dst: IpAddr,
    src_port: u16,
    dst_port: u16,
}

impl Key {
    fn network_type(&self) -> &'static str {
        match self.src {
            IpAddr::V4(_) => "ipv4",
            IpAddr::V6(_) => "ipv6",
        }
    }
}

/// Tells apart successive handshakes on the same [`Key`].
#[derive(Debug, PartialEq, Eq)]
enum Id {
    /// The initial sequence number of the SYN.
    Isn(u32),
    /// The source connection ID of the client's Initial.
    Scid(SmallVec<[u8; QUIC_MAX_CID_LEN]>),
}

struct Started {
    id: Id,
    sent_at: Timestamp,
}

/// The responder's answer to the handshake with `key` and `id`.
struct Answer {
    key: Key,
    id: Id,
    error_type: Option<&'static str>,
}

#[derive(Default)]
struct InFlight {
    handshakes: HashMap<Key, Started>,
}

impl InFlight {
    fn start(&mut self, packet: &IpPacket, now: Timestamp) {
        let Some((key, id)) = initiation(packet) else {
            return;
        };
        let is_full = self.handshakes.len() >= MAX_IN_FLIGHT;

        match self.handshakes.entry(key) {
            Entry::Occupied(retransmit) if retransmit.get().id == id => {}
            Entry::Occupied(mut previous) => {
                previous.insert(Started { id, sent_at: now });
            }
            Entry::Vacant(_) if is_full => {}
            Entry::Vacant(new) => {
                new.insert(Started { id, sent_at: now });
            }
        }
    }

    fn complete(&mut self, packet: &IpPacket, now: Timestamp) -> Option<Handshake> {
        let answer = answer(packet)?;

        let Entry::Occupied(started) = self.handshakes.entry(answer.key) else {
            return None;
        };
        if started.get().id != answer.id {
            return None;
        }

        Some(Handshake {
            transport: answer.key.transport,
            duration: now.duration_since(started.remove().sent_at),
            error_type: answer.error_type,
            network_type: answer.key.network_type(),
        })
    }

    fn expire(&mut self, now: Timestamp) -> impl Iterator<Item = Handshake> + '_ {
        self.handshakes
            .extract_if(move |_, started| now.duration_since(started.sent_at) >= TIMEOUT)
            .map(|(key, _)| Handshake {
                transport: key.transport,
                duration: TIMEOUT,
                error_type: Some("timeout"),
                network_type: key.network_type(),
            })
    }
}

/// Returns the key and ID of the handshake `packet` starts: a TCP SYN or a QUIC client Initial.
fn initiation(packet: &IpPacket) -> Option<(Key, Id)> {
    if let Some(udp) = packet.as_udp() {
        let (QuicPacket::Initial, _, scid) = quic_long_header(udp.payload())? else {
            return None;
        };
        let key = Key {
            transport: Transport::Quic,
            src: packet.source(),
            dst: packet.destination(),
            src_port: udp.source_port(),
            dst_port: udp.destination_port(),
        };

        return Some((key, Id::Scid(SmallVec::from_slice(scid))));
    }

    let flags = packet.tcp_flags()?;
    if flags & (TcpFlags::SYN | TcpFlags::ACK) != TcpFlags::SYN {
        return None;
    }
    let tcp = packet.as_tcp()?;
    let key = Key {
        transport: Transport::Tcp,
        src: packet.source(),
        dst: packet.destination(),
        src_port: tcp.source_port(),
        dst_port: tcp.destination_port(),
    };

    Some((key, Id::Isn(tcp.sequence_number())))
}

/// Returns the handshake `packet` answers: a TCP SYN-ACK or RST-ACK, or a QUIC server Initial, Retry or Version Negotiation.
fn answer(packet: &IpPacket) -> Option<Answer> {
    if let Some(udp) = packet.as_udp() {
        let (quic, dcid, _) = quic_long_header(udp.payload())?;
        let error_type = match quic {
            QuicPacket::Initial => None,
            QuicPacket::Retry => None,
            QuicPacket::VersionNegotiation => Some("version_negotiation"),
        };
        let key = Key {
            transport: Transport::Quic,
            src: packet.destination(),
            dst: packet.source(),
            src_port: udp.destination_port(),
            dst_port: udp.source_port(),
        };

        return Some(Answer {
            key,
            id: Id::Scid(SmallVec::from_slice(dcid)),
            error_type,
        });
    }

    let flags = packet.tcp_flags()? & (TcpFlags::SYN | TcpFlags::ACK | TcpFlags::RST);
    let error_type = match flags {
        f if f == TcpFlags::SYN | TcpFlags::ACK => None,
        f if f == TcpFlags::RST | TcpFlags::ACK => Some("reset"),
        _ => return None,
    };
    let tcp = packet.as_tcp()?;
    let key = Key {
        transport: Transport::Tcp,
        src: packet.destination(),
        dst: packet.source(),
        src_port: tcp.destination_port(),
        dst_port: tcp.source_port(),
    };

    Some(Answer {
        key,
        id: Id::Isn(tcp.acknowledgment_number().wrapping_sub(1)),
        error_type,
    })
}

enum QuicPacket {
    Initial,
    Retry,
    VersionNegotiation,
}

/// Parses a QUIC v1 or v2 long header (RFC 9000 section 17.2, RFC 9369) up to the destination and source connection IDs.
///
/// The fixed bit is not checked because RFC 9287 allows greasing it.
fn quic_long_header(payload: &[u8]) -> Option<(QuicPacket, &[u8], &[u8])> {
    let (&first, rest) = payload.split_first()?;
    if first & 0x80 == 0 {
        return None;
    }
    let (version, rest) = rest.split_first_chunk::<4>()?;
    let packet = match (u32::from_be_bytes(*version), (first >> 4) & 0x03) {
        (0, _) => QuicPacket::VersionNegotiation,
        (QUIC_V1, 0) => QuicPacket::Initial,
        (QUIC_V1, 3) => QuicPacket::Retry,
        (QUIC_V2, 1) => QuicPacket::Initial,
        (QUIC_V2, 0) => QuicPacket::Retry,
        _ => return None,
    };
    let (dcid, rest) = connection_id(rest)?;
    let (scid, _) = connection_id(rest)?;

    Some((packet, dcid, scid))
}

fn connection_id(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let (&len, rest) = bytes.split_first()?;
    let len = usize::from(len);
    if len > QUIC_MAX_CID_LEN {
        return None;
    }

    rest.split_at_checked(len)
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use super::*;

    const CLIENT: Ipv4Addr = Ipv4Addr::new(100, 64, 0, 1);
    const SERVER: Ipv4Addr = Ipv4Addr::new(10, 0, 0, 1);
    const ISN: u32 = 1000;
    const CLIENT_CID: &[u8] = &[1, 2, 3, 4];
    const SERVER_CID: &[u8] = &[5, 6, 7, 8, 9, 10, 11, 12];
    const V1_INITIAL: u8 = 0xc0;
    const V1_RETRY: u8 = 0xf0;
    const V2_INITIAL: u8 = 0xd0;
    const V2_RETRY: u8 = 0xc0;
    const V2_HANDSHAKE: u8 = 0xf0;

    #[test]
    fn syn_ack_completes_handshake() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        let handshake = in_flight.complete(&syn_ack(ISN + 1), at(25));

        assert_eq!(handshake, Some(completed(25)));
    }

    #[test]
    fn retransmitted_syn_does_not_restart_timer() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        in_flight.start(&syn(ISN), at(1000));
        let handshake = in_flight.complete(&syn_ack(ISN + 1), at(1010));

        assert_eq!(handshake, Some(completed(1010)));
    }

    #[test]
    fn new_isn_restarts_timer() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        in_flight.start(&syn(ISN + 5000), at(1000));
        let handshake = in_flight.complete(&syn_ack(ISN + 5001), at(1010));

        assert_eq!(handshake, Some(completed(10)));
    }

    #[test]
    fn rst_completes_handshake_as_reset() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        let handshake = in_flight.complete(&rst_ack(ISN + 1), at(5));

        assert_eq!(
            handshake,
            Some(Handshake {
                transport: Transport::Tcp,
                duration: SignedDuration::from_millis(5),
                error_type: Some("reset"),
                network_type: "ipv4",
            })
        );
    }

    #[test]
    fn wrong_ack_is_ignored() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        let wrong = in_flight.complete(&syn_ack(ISN + 2), at(5));
        let right = in_flight.complete(&syn_ack(ISN + 1), at(10));

        assert_eq!(wrong, None);
        assert_eq!(right, Some(completed(10)));
    }

    #[test]
    fn unanswered_syn_times_out() {
        let mut in_flight = InFlight::default();

        in_flight.start(&syn(ISN), at(0));
        let before = in_flight.expire(at(29_999)).collect::<Vec<_>>();
        let after = in_flight.expire(at(30_000)).collect::<Vec<_>>();
        let late_answer = in_flight.complete(&syn_ack(ISN + 1), at(30_001));

        assert_eq!(before, vec![]);
        assert_eq!(
            after,
            vec![Handshake {
                transport: Transport::Tcp,
                duration: TIMEOUT,
                error_type: Some("timeout"),
                network_type: "ipv4",
            }]
        );
        assert_eq!(late_answer, None);
    }

    #[test]
    fn quic_v1_initial_completes_handshake() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(0));
        let handshake = in_flight.complete(&server_quic(V1_INITIAL, QUIC_V1, CLIENT_CID), at(25));

        assert_eq!(handshake, Some(quic_completed(25, None)));
    }

    #[test]
    fn quic_v2_retry_completes_handshake() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V2_INITIAL, QUIC_V2), at(0));
        let handshake_packet =
            in_flight.complete(&server_quic(V2_HANDSHAKE, QUIC_V2, CLIENT_CID), at(5));
        let retry = in_flight.complete(&server_quic(V2_RETRY, QUIC_V2, CLIENT_CID), at(10));

        assert_eq!(handshake_packet, None);
        assert_eq!(retry, Some(quic_completed(10, None)));
    }

    #[test]
    fn quic_v1_retry_completes_handshake() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(0));
        let handshake = in_flight.complete(&server_quic(V1_RETRY, QUIC_V1, CLIENT_CID), at(10));

        assert_eq!(handshake, Some(quic_completed(10, None)));
    }

    #[test]
    fn quic_version_negotiation_completes_handshake_as_error() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(0));
        let handshake = in_flight.complete(&server_quic(0x80, 0, CLIENT_CID), at(10));

        assert_eq!(
            handshake,
            Some(quic_completed(10, Some("version_negotiation")))
        );
    }

    #[test]
    fn retransmitted_quic_initial_does_not_restart_timer() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(0));
        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(1000));
        let handshake = in_flight.complete(&server_quic(V1_INITIAL, QUIC_V1, CLIENT_CID), at(1010));

        assert_eq!(handshake, Some(quic_completed(1010, None)));
    }

    #[test]
    fn quic_answer_to_other_connection_id_is_ignored() {
        let mut in_flight = InFlight::default();

        in_flight.start(&client_initial(V1_INITIAL, QUIC_V1), at(0));
        let handshake = in_flight.complete(&server_quic(V1_INITIAL, QUIC_V1, SERVER_CID), at(10));

        assert_eq!(handshake, None);
    }

    #[test]
    fn short_header_and_malformed_quic_packets_are_ignored() {
        let mut in_flight = InFlight::default();
        let initial = quic_payload(V1_INITIAL, QUIC_V1, SERVER_CID, CLIENT_CID);
        let mut too_long_cid = initial.clone();
        too_long_cid[5] = 21;

        for payload in [
            vec![0x40, 1, 2, 3, 4, 5, 6, 7, 8],
            initial[..initial.len() - 1].to_vec(),
            too_long_cid,
        ] {
            in_flight.start(&client_udp(&payload), at(0));
        }
        let handshake = in_flight.complete(&server_quic(V1_INITIAL, QUIC_V1, CLIENT_CID), at(10));

        assert_eq!(handshake, None);
    }

    fn completed(millis: i64) -> Handshake {
        Handshake {
            transport: Transport::Tcp,
            duration: SignedDuration::from_millis(millis),
            error_type: None,
            network_type: "ipv4",
        }
    }

    fn quic_completed(millis: i64, error_type: Option<&'static str>) -> Handshake {
        Handshake {
            transport: Transport::Quic,
            duration: SignedDuration::from_millis(millis),
            error_type,
            network_type: "ipv4",
        }
    }

    fn at(millis: i64) -> Timestamp {
        Timestamp::UNIX_EPOCH + SignedDuration::from_millis(millis)
    }

    fn syn(isn: u32) -> IpPacket {
        let flags = ip_packet::make::TcpFlags {
            syn: true,
            ..Default::default()
        };

        ip_packet::make::tcp_packet_with_options(CLIENT, SERVER, 50000, 443, isn, flags, &[], &[])
            .expect("valid TCP packet")
    }

    fn syn_ack(ack: u32) -> IpPacket {
        reply(
            ip_packet::make::TcpFlags {
                syn: true,
                ack: true,
                rst: false,
            },
            ack,
        )
    }

    fn rst_ack(ack: u32) -> IpPacket {
        reply(
            ip_packet::make::TcpFlags {
                syn: false,
                ack: true,
                rst: true,
            },
            ack,
        )
    }

    /// Builds a reply from the server; `make::tcp_packet` can't set the acknowledgment number.
    fn reply(flags: ip_packet::make::TcpFlags, ack: u32) -> IpPacket {
        const ACK_OFFSET: usize = 20 + 8;

        let packet = ip_packet::make::tcp_packet(SERVER, CLIENT, 443, 50000, flags, &[])
            .expect("valid TCP packet");

        let len = packet.packet().len();
        let mut buf = ip_packet::packet_buffer();
        buf[..len].copy_from_slice(packet.packet());
        buf[ACK_OFFSET..ACK_OFFSET + 4].copy_from_slice(&ack.to_be_bytes());

        IpPacket::new(buf, len).expect("valid TCP packet")
    }

    fn client_initial(first: u8, version: u32) -> IpPacket {
        client_udp(&quic_payload(first, version, SERVER_CID, CLIENT_CID))
    }

    fn server_quic(first: u8, version: u32, dcid: &[u8]) -> IpPacket {
        ip_packet::make::udp_packet(
            SERVER,
            CLIENT,
            443,
            50000,
            &quic_payload(first, version, dcid, SERVER_CID),
        )
        .expect("valid UDP packet")
    }

    fn client_udp(payload: &[u8]) -> IpPacket {
        ip_packet::make::udp_packet(CLIENT, SERVER, 50000, 443, payload).expect("valid UDP packet")
    }

    fn quic_payload(first: u8, version: u32, dcid: &[u8], scid: &[u8]) -> Vec<u8> {
        [
            &[first][..],
            &version.to_be_bytes(),
            &[dcid.len() as u8],
            dcid,
            &[scid.len() as u8],
            scid,
        ]
        .concat()
    }
}
