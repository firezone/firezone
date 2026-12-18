use std::{
    collections::{HashMap, hash_map::Entry},
    net::IpAddr,
};

use ip_packet::{IpPacket, TcpFlags};
use jiff::{SignedDuration, Timestamp};
use opentelemetry::{KeyValue, metrics::Histogram};
use smallvec::SmallVec;

/// Records how the host answers the TCP and QUIC handshake answers delivered to it through the TUN device.
///
/// For TCP (`network.transport=tcp`), the host opens with a SYN, we deliver the SYN-ACK and the host acknowledges it with an ACK.
/// For QUIC (`network.transport=quic`), the host opens with an Initial, we deliver the server's Initial or Retry and the host acknowledges it
/// by addressing its next long-header packet to the server's connection ID (RFC 9000 section 7.2).
///
/// The clock starts when the answer is delivered. A host that sends its SYN or Initial again instead records `error.type=retransmit`;
/// one that does neither before the timeout records `error.type=timeout` and the timeout itself.
pub struct FlowHandshakes {
    histogram: Histogram<f64>,
    handshakes: Handshakes,
}

const TIMEOUT: SignedDuration = SignedDuration::from_secs(30);
const MAX_TRACKED: usize = 1024;

/// How long after delivering an answer a repeated request is taken to have been sent before the host saw the answer.
///
/// This covers the time between the host writing a packet and us reading it from the TUN device.
const GRACE: SignedDuration = SignedDuration::from_millis(10);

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
                    "Time from delivering a handshake answer to the TUN device until the host acknowledges it, repeats its request or times out.",
                )
                .with_unit("s")
                .with_boundaries(vec![
                    0.00001, 0.000025, 0.00005, 0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005,
                    0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0,
                ])
                .build(),
            handshakes: Handshakes::default(),
        }
    }

    /// Handles a packet read from the TUN device.
    pub fn handle_outbound(&mut self, packet: &IpPacket, now: Timestamp) {
        let Some(measurement) = self.handshakes.on_sent(packet, now) else {
            return;
        };

        record(&self.histogram, measurement);
    }

    /// Handles a packet about to be written to the TUN device.
    pub fn handle_inbound(&mut self, packet: &IpPacket, now: Timestamp) {
        self.handshakes.on_delivered(packet, now);
    }

    /// Records the answers the host did not acknowledge before the timeout.
    pub fn handle_timeout(&mut self, now: Timestamp) {
        for measurement in self.handshakes.expire(now) {
            record(&self.histogram, measurement);
        }
    }
}

fn record(histogram: &Histogram<f64>, measurement: Measurement) {
    let network_transport = KeyValue::new("network.transport", measurement.transport.as_str());
    let network_type = KeyValue::new("network.type", measurement.network_type);
    let seconds = measurement.duration.as_secs_f64().max(0.0);

    match measurement.error_type {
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
struct Measurement {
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

/// Identifies a handshake in the direction of the host's packets.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct Key {
    transport: Transport,
    src: IpAddr,
    dst: IpAddr,
    src_port: u16,
    dst_port: u16,
}

impl Key {
    fn measurement(
        &self,
        duration: SignedDuration,
        error_type: Option<&'static str>,
    ) -> Measurement {
        Measurement {
            transport: self.transport,
            duration,
            error_type,
            network_type: match self.src {
                IpAddr::V4(_) => "ipv4",
                IpAddr::V6(_) => "ipv6",
            },
        }
    }
}

type ConnectionId = SmallVec<[u8; QUIC_MAX_CID_LEN]>;

/// The packet the host opens a handshake with.
#[derive(Debug, PartialEq, Eq)]
enum Request {
    /// A TCP SYN with its initial sequence number.
    Tcp { isn: u32 },
    /// A QUIC client Initial with its source and destination connection IDs.
    Quic {
        scid: ConnectionId,
        dcid: ConnectionId,
    },
}

/// What the host's acknowledgement of a delivered answer refers to.
enum Response {
    /// The initial sequence number of the SYN-ACK.
    Tcp { isn: u32 },
    /// The source connection ID of the server's Initial or Retry.
    Quic { scid: ConnectionId },
}

struct Handshake {
    request: Request,
    stage: Stage,
}

enum Stage {
    Requested { at: Timestamp },
    Answered { response: Response, at: Timestamp },
}

#[derive(Default)]
struct Handshakes {
    by_key: HashMap<Key, Handshake>,
}

impl Handshakes {
    fn on_sent(&mut self, packet: &IpPacket, now: Timestamp) -> Option<Measurement> {
        let (key, sent) = Sent::parse(packet)?;
        let request = sent.request();
        if self.by_key.is_empty() && request.is_none() {
            return None;
        }
        let is_full = self.by_key.len() >= MAX_TRACKED;

        let mut handshake = match self.by_key.entry(key) {
            Entry::Vacant(_) if is_full => return None,
            Entry::Vacant(vacant) => {
                vacant.insert(Handshake {
                    request: request?,
                    stage: Stage::Requested { at: now },
                });
                return None;
            }
            Entry::Occupied(handshake) => handshake,
        };

        match (&handshake.get().stage, request) {
            (Stage::Answered { response, at }, _) if sent.acknowledges(response) => {
                let duration = now.duration_since(*at);
                handshake.remove();

                Some(key.measurement(duration, None))
            }
            (Stage::Answered { at, .. }, Some(request))
                if request == handshake.get().request && now.duration_since(*at) < GRACE =>
            {
                None
            }
            (Stage::Answered { at, .. }, Some(request)) if request == handshake.get().request => {
                let duration = now.duration_since(*at);
                handshake.get_mut().stage = Stage::Requested { at: now };

                Some(key.measurement(duration, Some("retransmit")))
            }
            (Stage::Requested { .. }, Some(request)) if request == handshake.get().request => None,
            (_, Some(request)) => {
                handshake.insert(Handshake {
                    request,
                    stage: Stage::Requested { at: now },
                });

                None
            }
            (_, None) => None,
        }
    }

    fn on_delivered(&mut self, packet: &IpPacket, now: Timestamp) {
        if self.by_key.is_empty() {
            return;
        }
        let Some((key, answer)) = Answer::parse(packet) else {
            return;
        };
        let Some(handshake) = self.by_key.get_mut(&key) else {
            return;
        };

        match handshake.stage {
            Stage::Requested { .. } => {
                let Some(response) = answer.response_to(&handshake.request) else {
                    return;
                };

                handshake.stage = Stage::Answered { response, at: now };
            }
            Stage::Answered { .. } => {}
        }
    }

    fn expire(&mut self, now: Timestamp) -> impl Iterator<Item = Measurement> + '_ {
        self.by_key
            .extract_if(move |_, handshake| match handshake.stage {
                Stage::Requested { at } => now.duration_since(at) >= TIMEOUT,
                Stage::Answered { at, .. } => now.duration_since(at) >= TIMEOUT,
            })
            .filter_map(|(key, handshake)| match handshake.stage {
                Stage::Requested { .. } => None,
                Stage::Answered { .. } => Some(key.measurement(TIMEOUT, Some("timeout"))),
            })
    }
}

/// A packet the host sent that may open a handshake or acknowledge an answer.
enum Sent<'a> {
    Syn {
        isn: u32,
    },
    Ack {
        ack: u32,
    },
    Quic {
        initial: bool,
        dcid: &'a [u8],
        scid: &'a [u8],
    },
}

impl<'a> Sent<'a> {
    fn parse(packet: &'a IpPacket) -> Option<(Key, Self)> {
        if let Some(udp) = packet.as_udp() {
            let (kind, dcid, scid) = quic_long_header(udp.payload())?;
            let key = Key {
                transport: Transport::Quic,
                src: packet.source(),
                dst: packet.destination(),
                src_port: udp.source_port(),
                dst_port: udp.destination_port(),
            };
            let initial = match kind {
                LongHeader::Initial => true,
                LongHeader::Retry => false,
                LongHeader::Other => false,
            };

            return Some((
                key,
                Sent::Quic {
                    initial,
                    dcid,
                    scid,
                },
            ));
        }

        let flags = packet.tcp_flags()? & (TcpFlags::SYN | TcpFlags::ACK | TcpFlags::RST);
        let tcp = packet.as_tcp()?;
        let sent = match flags {
            f if f == TcpFlags::SYN => Sent::Syn {
                isn: tcp.sequence_number(),
            },
            f if f == TcpFlags::ACK => Sent::Ack {
                ack: tcp.acknowledgment_number(),
            },
            _ => return None,
        };
        let key = Key {
            transport: Transport::Tcp,
            src: packet.source(),
            dst: packet.destination(),
            src_port: tcp.source_port(),
            dst_port: tcp.destination_port(),
        };

        Some((key, sent))
    }

    fn request(&self) -> Option<Request> {
        match self {
            Sent::Syn { isn } => Some(Request::Tcp { isn: *isn }),
            Sent::Ack { .. } => None,
            Sent::Quic {
                initial: true,
                dcid,
                scid,
            } => Some(Request::Quic {
                scid: SmallVec::from_slice(scid),
                dcid: SmallVec::from_slice(dcid),
            }),
            Sent::Quic { initial: false, .. } => None,
        }
    }

    fn acknowledges(&self, response: &Response) -> bool {
        match (self, response) {
            (Sent::Ack { ack }, Response::Tcp { isn }) => *ack == isn.wrapping_add(1),
            (Sent::Quic { dcid, .. }, Response::Quic { scid }) => *dcid == scid.as_slice(),
            (Sent::Syn { .. }, _) | (Sent::Ack { .. }, _) | (Sent::Quic { .. }, _) => false,
        }
    }
}

/// A packet answering the host's request: a TCP SYN-ACK or a QUIC server Initial or Retry.
enum Answer<'a> {
    SynAck { isn: u32, ack: u32 },
    Quic { dcid: &'a [u8], scid: &'a [u8] },
}

impl<'a> Answer<'a> {
    /// Parses `packet` and returns it with the [`Key`] of the handshake it answers.
    fn parse(packet: &'a IpPacket) -> Option<(Key, Self)> {
        if let Some(udp) = packet.as_udp() {
            let (kind, dcid, scid) = quic_long_header(udp.payload())?;
            match kind {
                LongHeader::Initial => {}
                LongHeader::Retry => {}
                LongHeader::Other => return None,
            }
            let key = Key {
                transport: Transport::Quic,
                src: packet.destination(),
                dst: packet.source(),
                src_port: udp.destination_port(),
                dst_port: udp.source_port(),
            };

            return Some((key, Answer::Quic { dcid, scid }));
        }

        let flags = packet.tcp_flags()? & (TcpFlags::SYN | TcpFlags::ACK | TcpFlags::RST);
        if flags != TcpFlags::SYN | TcpFlags::ACK {
            return None;
        }
        let tcp = packet.as_tcp()?;
        let key = Key {
            transport: Transport::Tcp,
            src: packet.destination(),
            dst: packet.source(),
            src_port: tcp.destination_port(),
            dst_port: tcp.source_port(),
        };

        Some((
            key,
            Answer::SynAck {
                isn: tcp.sequence_number(),
                ack: tcp.acknowledgment_number(),
            },
        ))
    }

    fn response_to(&self, request: &Request) -> Option<Response> {
        match (self, request) {
            (Answer::SynAck { isn, ack }, Request::Tcp { isn: request })
                if *ack == request.wrapping_add(1) =>
            {
                Some(Response::Tcp { isn: *isn })
            }
            (Answer::Quic { dcid, scid }, Request::Quic { scid: request, .. })
                if *dcid == request.as_slice() =>
            {
                Some(Response::Quic {
                    scid: SmallVec::from_slice(scid),
                })
            }
            (Answer::SynAck { .. }, _) | (Answer::Quic { .. }, _) => None,
        }
    }
}

enum LongHeader {
    Initial,
    Retry,
    Other,
}

/// Parses a QUIC v1 or v2 long header (RFC 9000 section 17.2, RFC 9369) up to the destination and source connection IDs.
///
/// The fixed bit is not checked because RFC 9287 allows greasing it.
fn quic_long_header(payload: &[u8]) -> Option<(LongHeader, &[u8], &[u8])> {
    let (&first, rest) = payload.split_first()?;
    if first & 0x80 == 0 {
        return None;
    }
    let (version, rest) = rest.split_first_chunk::<4>()?;
    let kind = match (u32::from_be_bytes(*version), (first >> 4) & 0x03) {
        (QUIC_V1, 0) => LongHeader::Initial,
        (QUIC_V1, 3) => LongHeader::Retry,
        (QUIC_V1, _) => LongHeader::Other,
        (QUIC_V2, 1) => LongHeader::Initial,
        (QUIC_V2, 0) => LongHeader::Retry,
        (QUIC_V2, _) => LongHeader::Other,
        _ => return None,
    };
    let (dcid, rest) = connection_id(rest)?;
    let (scid, _) = connection_id(rest)?;

    Some((kind, dcid, scid))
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
    const SERVER_ISN: u32 = 7000;
    const CLIENT_CID: &[u8] = &[1, 2, 3, 4];
    const ORIGINAL_DCID: &[u8] = &[9, 9, 9, 9, 9, 9, 9, 9];
    const SERVER_CID: &[u8] = &[5, 6, 7, 8, 9, 10, 11, 12];
    const RETRY_CID: &[u8] = &[13, 14, 15, 16];
    const V1_INITIAL: u8 = 0xc0;
    const V1_HANDSHAKE: u8 = 0xe0;
    const V1_RETRY: u8 = 0xf0;
    const V2_INITIAL: u8 = 0xd0;
    const V2_HANDSHAKE: u8 = 0xf0;

    #[test]
    fn tcp_ack_acknowledges_syn_ack() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        handshakes.on_delivered(&syn_ack(SERVER_ISN, ISN + 1), at(25));
        let wrong_ack = handshakes.on_sent(&ack(SERVER_ISN + 2), at(25));
        let measurement = handshakes.on_sent(&ack(SERVER_ISN + 1), at(26));

        assert_eq!(wrong_ack, None);
        assert_eq!(measurement, Some(tcp(1, None)));
    }

    #[test]
    fn repeated_syn_after_grace_is_retransmit() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        handshakes.on_delivered(&syn_ack(SERVER_ISN, ISN + 1), at(25));
        let measurement = handshakes.on_sent(&syn(ISN), at(1000));

        assert_eq!(measurement, Some(tcp(975, Some("retransmit"))));
    }

    #[test]
    fn repeated_syn_within_grace_is_ignored() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        handshakes.on_delivered(&syn_ack(SERVER_ISN, ISN + 1), at(25));
        let repeat = handshakes.on_sent(&syn(ISN), at(30));
        let measurement = handshakes.on_sent(&ack(SERVER_ISN + 1), at(31));

        assert_eq!(repeat, None);
        assert_eq!(measurement, Some(tcp(6, None)));
    }

    #[test]
    fn repeated_syn_before_answer_keeps_handshake() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        handshakes.on_sent(&syn(ISN), at(1000));
        handshakes.on_delivered(&syn_ack(SERVER_ISN, ISN + 1), at(1010));
        let measurement = handshakes.on_sent(&ack(SERVER_ISN + 1), at(1011));

        assert_eq!(measurement, Some(tcp(1, None)));
    }

    #[test]
    fn unacknowledged_answer_times_out() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        handshakes.on_delivered(&syn_ack(SERVER_ISN, ISN + 1), at(25));
        let before = handshakes.expire(at(30_024)).collect::<Vec<_>>();
        let after = handshakes.expire(at(30_025)).collect::<Vec<_>>();
        let late_ack = handshakes.on_sent(&ack(SERVER_ISN + 1), at(30_026));

        assert_eq!(before, vec![]);
        assert_eq!(after, vec![tcp(30_000, Some("timeout"))]);
        assert_eq!(late_ack, None);
    }

    #[test]
    fn unanswered_request_expires_without_measurement() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&syn(ISN), at(0));
        let expired = handshakes.expire(at(30_000)).collect::<Vec<_>>();

        assert_eq!(expired, vec![]);
        assert!(handshakes.by_key.is_empty());
    }

    #[test]
    fn quic_v1_packet_to_server_cid_acknowledges_initial() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, ORIGINAL_DCID), at(0));
        handshakes.on_delivered(&server_quic(V1_INITIAL, QUIC_V1, SERVER_CID), at(25));
        let measurement = handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, SERVER_CID), at(27));

        assert_eq!(measurement, Some(quic(2, None)));
    }

    #[test]
    fn quic_v2_packet_to_server_cid_acknowledges_initial() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&client_quic(V2_INITIAL, QUIC_V2, ORIGINAL_DCID), at(0));
        handshakes.on_delivered(&server_quic(V2_HANDSHAKE, QUIC_V2, SERVER_CID), at(20));
        handshakes.on_delivered(&server_quic(V2_INITIAL, QUIC_V2, SERVER_CID), at(25));
        let measurement =
            handshakes.on_sent(&client_quic(V2_HANDSHAKE, QUIC_V2, SERVER_CID), at(27));

        assert_eq!(measurement, Some(quic(2, None)));
    }

    #[test]
    fn quic_initial_to_retry_cid_acknowledges_retry() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, ORIGINAL_DCID), at(0));
        handshakes.on_delivered(&server_quic(V1_RETRY, QUIC_V1, RETRY_CID), at(25));
        let measurement = handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, RETRY_CID), at(26));

        assert_eq!(measurement, Some(quic(1, None)));
    }

    #[test]
    fn quic_initial_to_original_dcid_after_grace_is_retransmit() {
        let mut handshakes = Handshakes::default();

        handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, ORIGINAL_DCID), at(0));
        handshakes.on_delivered(&server_quic(V1_INITIAL, QUIC_V1, SERVER_CID), at(25));
        let measurement =
            handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, ORIGINAL_DCID), at(325));

        assert_eq!(measurement, Some(quic(300, Some("retransmit"))));
    }

    #[test]
    fn unrelated_short_header_and_malformed_packets_are_ignored() {
        let mut handshakes = Handshakes::default();
        let initial = quic_payload(V1_INITIAL, QUIC_V1, ORIGINAL_DCID, CLIENT_CID);
        let mut too_long_cid = initial.clone();
        too_long_cid[5] = 21;

        handshakes.on_sent(&client_quic(V1_INITIAL, QUIC_V1, ORIGINAL_DCID), at(0));
        handshakes.on_delivered(&server_quic(V1_INITIAL, QUIC_V1, SERVER_CID), at(25));
        let measurements = [
            client_udp(&[0x40, 5, 6, 7, 8, 9, 10, 11, 12]),
            client_udp(&initial[..initial.len() - 1]),
            client_udp(&too_long_cid),
            client_quic(V1_HANDSHAKE, QUIC_V1, RETRY_CID),
            ack(SERVER_ISN + 1),
        ]
        .map(|packet| handshakes.on_sent(&packet, at(26)));

        assert_eq!(measurements, [None, None, None, None, None]);
        assert_eq!(handshakes.by_key.len(), 1);
    }

    fn tcp(millis: i64, error_type: Option<&'static str>) -> Measurement {
        Measurement {
            transport: Transport::Tcp,
            duration: SignedDuration::from_millis(millis),
            error_type,
            network_type: "ipv4",
        }
    }

    fn quic(millis: i64, error_type: Option<&'static str>) -> Measurement {
        Measurement {
            transport: Transport::Quic,
            ..tcp(millis, error_type)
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

        tcp_packet(CLIENT, SERVER, isn, 0, flags)
    }

    fn ack(ack: u32) -> IpPacket {
        let flags = ip_packet::make::TcpFlags {
            ack: true,
            ..Default::default()
        };

        tcp_packet(CLIENT, SERVER, ISN + 1, ack, flags)
    }

    fn syn_ack(isn: u32, ack: u32) -> IpPacket {
        let flags = ip_packet::make::TcpFlags {
            syn: true,
            ack: true,
            rst: false,
        };

        tcp_packet(SERVER, CLIENT, isn, ack, flags)
    }

    /// Builds a TCP packet between the client's and the server's port; `make::tcp_packet_with_options` can't set the acknowledgment number.
    fn tcp_packet(
        src: Ipv4Addr,
        dst: Ipv4Addr,
        seq: u32,
        ack: u32,
        flags: ip_packet::make::TcpFlags,
    ) -> IpPacket {
        const ACK_OFFSET: usize = 20 + 8;

        let (sport, dport) = if src == CLIENT {
            (50000, 443)
        } else {
            (443, 50000)
        };
        let packet =
            ip_packet::make::tcp_packet_with_options(src, dst, sport, dport, seq, flags, &[], &[])
                .expect("valid TCP packet");

        let len = packet.packet().len();
        let mut buf = ip_packet::packet_buffer();
        buf[..len].copy_from_slice(packet.packet());
        buf[ACK_OFFSET..ACK_OFFSET + 4].copy_from_slice(&ack.to_be_bytes());

        IpPacket::new(buf, len).expect("valid TCP packet")
    }

    fn client_quic(first: u8, version: u32, dcid: &[u8]) -> IpPacket {
        client_udp(&quic_payload(first, version, dcid, CLIENT_CID))
    }

    fn server_quic(first: u8, version: u32, scid: &[u8]) -> IpPacket {
        ip_packet::make::udp_packet(
            SERVER,
            CLIENT,
            443,
            50000,
            &quic_payload(first, version, CLIENT_CID, scid),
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
