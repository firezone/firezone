use std::{
    collections::{HashMap, hash_map::Entry},
    net::IpAddr,
};

use ip_packet::{IpPacket, TcpFlags};
use jiff::{SignedDuration, Timestamp};
use opentelemetry::{KeyValue, metrics::Histogram};

/// Records how long the TCP handshakes of forwarded flows take, from forwarding the initiator's SYN until the responder's SYN-ACK, RST or a timeout.
///
/// Handshakes carry `network.transport=tcp`. Successful handshakes carry no `error.type`; those answered with an RST carry `error.type=reset`,
/// those without an answer before the timeout carry `error.type=timeout` and record the timeout itself.
pub struct TcpHandshakes {
    histogram: Histogram<f64>,
    in_flight: InFlight,
}

const TIMEOUT: SignedDuration = SignedDuration::from_secs(30);
const MAX_IN_FLIGHT: usize = 1024;

impl TcpHandshakes {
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
    let network_transport = KeyValue::new("network.transport", "tcp");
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
    duration: SignedDuration,
    error_type: Option<&'static str>,
    network_type: &'static str,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct Tuple {
    src: IpAddr,
    dst: IpAddr,
    src_port: u16,
    dst_port: u16,
}

impl Tuple {
    fn network_type(&self) -> &'static str {
        match self.src {
            IpAddr::V4(_) => "ipv4",
            IpAddr::V6(_) => "ipv6",
        }
    }
}

struct Syn {
    isn: u32,
    sent_at: Timestamp,
}

#[derive(Default)]
struct InFlight {
    syns: HashMap<Tuple, Syn>,
}

impl InFlight {
    fn start(&mut self, packet: &IpPacket, now: Timestamp) {
        let Some(flags) = packet.tcp_flags() else {
            return;
        };
        if flags & (TcpFlags::SYN | TcpFlags::ACK) != TcpFlags::SYN {
            return;
        }
        let Some(tcp) = packet.as_tcp() else {
            return;
        };

        let isn = tcp.sequence_number();
        let is_full = self.syns.len() >= MAX_IN_FLIGHT;
        let tuple = Tuple {
            src: packet.source(),
            dst: packet.destination(),
            src_port: tcp.source_port(),
            dst_port: tcp.destination_port(),
        };

        match self.syns.entry(tuple) {
            Entry::Occupied(retransmit) if retransmit.get().isn == isn => {}
            Entry::Occupied(mut previous) => {
                previous.insert(Syn { isn, sent_at: now });
            }
            Entry::Vacant(_) if is_full => {}
            Entry::Vacant(new) => {
                new.insert(Syn { isn, sent_at: now });
            }
        }
    }

    fn complete(&mut self, packet: &IpPacket, now: Timestamp) -> Option<Handshake> {
        let flags = packet.tcp_flags()? & (TcpFlags::SYN | TcpFlags::ACK | TcpFlags::RST);
        let error_type = match flags {
            f if f == TcpFlags::SYN | TcpFlags::ACK => None,
            f if f == TcpFlags::RST | TcpFlags::ACK => Some("reset"),
            _ => return None,
        };
        let tcp = packet.as_tcp()?;

        let tuple = Tuple {
            src: packet.destination(),
            dst: packet.source(),
            src_port: tcp.destination_port(),
            dst_port: tcp.source_port(),
        };
        let Entry::Occupied(syn) = self.syns.entry(tuple) else {
            return None;
        };
        if tcp.acknowledgment_number() != syn.get().isn.wrapping_add(1) {
            return None;
        }

        Some(Handshake {
            duration: now.duration_since(syn.remove().sent_at),
            error_type,
            network_type: tuple.network_type(),
        })
    }

    fn expire(&mut self, now: Timestamp) -> impl Iterator<Item = Handshake> + '_ {
        self.syns
            .extract_if(move |_, syn| now.duration_since(syn.sent_at) >= TIMEOUT)
            .map(|(tuple, _)| Handshake {
                duration: TIMEOUT,
                error_type: Some("timeout"),
                network_type: tuple.network_type(),
            })
    }
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use super::*;

    const CLIENT: Ipv4Addr = Ipv4Addr::new(100, 64, 0, 1);
    const SERVER: Ipv4Addr = Ipv4Addr::new(10, 0, 0, 1);
    const ISN: u32 = 1000;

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
                duration: TIMEOUT,
                error_type: Some("timeout"),
                network_type: "ipv4",
            }]
        );
        assert_eq!(late_answer, None);
    }

    fn completed(millis: i64) -> Handshake {
        Handshake {
            duration: SignedDuration::from_millis(millis),
            error_type: None,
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
}
