//! A survey of the largest packet each validated path carries towards the peer.
//!
//! Its messages are UDP datagrams inside the tunnel between two addresses of the `100::/64`
//! discard prefix (RFC 6666). Each starts with a type and a version byte. Both peers survey their
//! own direction of a path independently.
//!
//! Every round sends a probe padded to the size under test together with a control probe that fits
//! through any path. The padded probe counts as lost only if the control was acknowledged, so
//! general loss is not mistaken for a size limit.

use std::collections::{BTreeMap, VecDeque};
use std::net::{IpAddr, Ipv6Addr, SocketAddr};
use std::time::Duration;

use anyhow::{Context as _, Result};
use ip_packet::{DATA_CHANNEL_OVERHEAD, IpPacket, Ipv6HeaderSlice, UdpSlice, WG_OVERHEAD};
use jiff::Timestamp;

const SRC: Ipv6Addr = Ipv6Addr::new(0x0100, 0, 0, 0, 0, 0xdead, 0x01ce, 0x0003);
const DST: Ipv6Addr = Ipv6Addr::new(0x0100, 0, 0, 0, 0, 0xdead, 0x01ce, 0x0004);
const PORT: u16 = 6666;

const VERSION: u8 = 1;
const SIZE_PROBE: u8 = 1;
const SIZE_ACK: u8 = 2;

/// How long a round waits for its acknowledgements.
const ROUND_TIMEOUT: Duration = Duration::from_secs(2);
/// Lost padded probes after which a size counts as not carried by the path.
const MAX_LOST: u8 = 3;
/// Rounds per size after which the survey gives up on a lossy path.
const MAX_ROUNDS: u8 = 6;

/// The largest packet any path carries.
const BASE_SIZE: usize = 1280;
/// A WireGuard handshake initiation carrying an ML-KEM-768 encapsulation key.
const HYBRID_INIT_LEN: usize = 148 + 1184;

type Pair = (SocketAddr, SocketAddr);

/// Returns whether `packet` is addressed from or to one of the survey addresses.
pub(crate) fn is_survey_traffic(packet: &IpPacket) -> bool {
    [packet.source(), packet.destination()]
        .iter()
        .any(|addr| *addr == IpAddr::V6(SRC) || *addr == IpAddr::V6(DST))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Message {
    /// A probe whose IP packet is `len` bytes long.
    SizeProbe { seq: u16, len: u16 },
    /// Acknowledges a [`Message::SizeProbe`] whose IP packet arrived with `len` bytes.
    SizeAck { seq: u16, len: u16 },
}

impl Message {
    pub(crate) fn decode(packet: &IpPacket) -> Option<Self> {
        if packet.source() != IpAddr::V6(SRC) || packet.destination() != IpAddr::V6(DST) {
            return None;
        }

        let udp = packet.as_udp()?;
        if udp.source_port() != PORT || udp.destination_port() != PORT {
            return None;
        }

        match udp.payload() {
            [SIZE_PROBE, VERSION, s0, s1, ..] => Some(Self::SizeProbe {
                seq: u16::from_be_bytes([*s0, *s1]),
                len: u16::try_from(packet.packet().len()).ok()?,
            }),
            [SIZE_ACK, VERSION, s0, s1, l0, l1, ..] => Some(Self::SizeAck {
                seq: u16::from_be_bytes([*s0, *s1]),
                len: u16::from_be_bytes([*l0, *l1]),
            }),
            _ => None,
        }
    }

    pub(crate) fn encode(self) -> Result<IpPacket> {
        let payload = match self {
            Message::SizeProbe { seq, len } => {
                let [s0, s1] = seq.to_be_bytes();
                let header = [SIZE_PROBE, VERSION, s0, s1];
                let padded = usize::from(len)
                    .checked_sub(Ipv6HeaderSlice::LEN + UdpSlice::HEADER_LEN)
                    .filter(|padded| *padded >= header.len())
                    .context("Size probe is too small")?;

                let mut payload = vec![0; padded];
                payload[..header.len()].copy_from_slice(&header);

                payload
            }
            Message::SizeAck { seq, len } => {
                let [s0, s1] = seq.to_be_bytes();
                let [l0, l1] = len.to_be_bytes();

                vec![SIZE_ACK, VERSION, s0, s1, l0, l1]
            }
        };

        let packet = ip_packet::make::oversized_udp6_packet(SRC, DST, PORT, PORT, &payload)?;

        Ok(packet)
    }
}

/// A message to send on a pair.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Transmit {
    pub(crate) local: SocketAddr,
    pub(crate) remote: SocketAddr,
    pub(crate) message: Message,
}

/// The largest outer IP packet, in bytes, confirmed to cross a pair from us to the peer.
///
/// The outer IP header is counted for the pair's address family, which on a relayed path is that
/// of the hop between relay and peer.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Measured {
    pub(crate) local: SocketAddr,
    pub(crate) remote: SocketAddr,
    pub(crate) mtu: usize,
}

/// The surveys of one connection's pairs, each surveyed once.
///
/// Probes from the peer are answered even if surveying our own pairs is disabled.
pub(crate) struct Surveys {
    enabled: bool,
    pairs: BTreeMap<Pair, State>,
    transmits: VecDeque<Transmit>,
    measurements: VecDeque<Measured>,
    last_now: Option<Timestamp>,
}

enum State {
    Surveying(Survey),
    Done,
}

impl Surveys {
    pub(crate) fn new(enabled: bool) -> Self {
        Self {
            enabled,
            pairs: BTreeMap::default(),
            transmits: VecDeque::default(),
            measurements: VecDeque::default(),
            last_now: None,
        }
    }

    pub(crate) fn is_enabled(&self) -> bool {
        self.enabled
    }

    pub(crate) fn on_path_validated(&mut self, pair: Pair, relayed: bool, now: Timestamp) {
        self.last_now = Some(now);

        if !self.enabled || self.pairs.contains_key(&pair) {
            return;
        }

        tracing::debug!(local = %pair.0, remote = %pair.1, "Surveying path MTU");

        let survey = Survey::new(pair, relayed, now, &mut self.transmits);
        self.pairs.insert(pair, State::Surveying(survey));
    }

    /// Drops the state of every pair that `exists` rejects.
    pub(crate) fn remove_pairs(&mut self, exists: impl Fn(&Pair) -> bool) {
        for _ in self.pairs.extract_if(.., |pair, _| !exists(pair)) {}
    }

    pub(crate) fn handle_message(&mut self, message: Message, pair: Pair, now: Timestamp) {
        self.last_now = Some(now);

        match message {
            Message::SizeProbe { seq, len } => {
                self.transmits.push_back(Transmit {
                    local: pair.0,
                    remote: pair.1,
                    message: Message::SizeAck { seq, len },
                });
            }
            Message::SizeAck { seq, len } => {
                let Some(state) = self.pairs.get_mut(&pair) else {
                    tracing::trace!(local = %pair.0, remote = %pair.1, "Ignoring size ack without survey");
                    return;
                };
                let State::Surveying(survey) = state else {
                    return;
                };
                let Some(outcome) = survey.handle_ack(seq, len, now, &mut self.transmits) else {
                    return;
                };

                *state = State::Done;
                record(pair, outcome, &mut self.measurements);
            }
        }
    }

    pub(crate) fn poll_timeout(&self) -> Option<Timestamp> {
        let pending = self.last_now.filter(|_| !self.transmits.is_empty());

        self.pairs
            .values()
            .filter_map(|state| match state {
                State::Surveying(survey) => Some(survey.round.deadline),
                State::Done => None,
            })
            .chain(pending)
            .min()
    }

    pub(crate) fn handle_timeout(&mut self, now: Timestamp) {
        self.last_now = Some(now);

        for (pair, state) in &mut self.pairs {
            let State::Surveying(survey) = state else {
                continue;
            };
            let Some(outcome) = survey.handle_timeout(now, &mut self.transmits) else {
                continue;
            };

            *state = State::Done;
            record(*pair, outcome, &mut self.measurements);
        }
    }

    pub(crate) fn poll_transmit(&mut self) -> Option<Transmit> {
        self.transmits.pop_front()
    }

    pub(crate) fn poll_measurement(&mut self) -> Option<Measured> {
        self.measurements.pop_front()
    }
}

fn record(pair: Pair, outcome: Outcome, measurements: &mut VecDeque<Measured>) {
    match outcome {
        Outcome::Measured(mtu) => {
            tracing::debug!(local = %pair.0, remote = %pair.1, %mtu, "Measured path MTU");

            measurements.push_back(Measured {
                local: pair.0,
                remote: pair.1,
                mtu,
            });
        }
        Outcome::Abandoned => {}
    }
}

struct Survey {
    pair: Pair,
    /// What the path adds to an inner IP packet: the outer IP and UDP headers, channel data if
    /// relayed and WireGuard.
    overhead: usize,
    /// Index into [`Survey::sizes`]; `0` is the base size.
    step: usize,
    largest_confirmed: Option<usize>,
    round: Round,
    rounds: u8,
    lost: u8,
    next_seq: u16,
}

struct Round {
    /// The base-size probe sent alongside a larger one.
    control: Option<u16>,
    /// `true` without a control, so that every unacknowledged base probe counts as lost.
    control_acked: bool,
    padded: u16,
    deadline: Timestamp,
}

enum Outcome {
    /// The largest outer IP packet confirmed to cross the path.
    Measured(usize),
    /// The path is too lossy to tell.
    Abandoned,
}

impl Survey {
    fn new(pair: Pair, relayed: bool, now: Timestamp, transmits: &mut VecDeque<Transmit>) -> Self {
        let ip_header = if pair.0.is_ipv4() { 20 } else { 40 };
        let channel_data = if relayed { DATA_CHANNEL_OVERHEAD } else { 0 };

        let mut survey = Self {
            pair,
            overhead: ip_header + 8 + channel_data + WG_OVERHEAD,
            step: 0,
            largest_confirmed: None,
            round: Round {
                control: None,
                control_acked: false,
                padded: 0,
                deadline: now,
            },
            rounds: 0,
            lost: 0,
            next_seq: 0,
        };
        survey.send_round(now, transmits);

        survey
    }

    fn handle_ack(
        &mut self,
        seq: u16,
        len: u16,
        now: Timestamp,
        transmits: &mut VecDeque<Transmit>,
    ) -> Option<Outcome> {
        if self.round.control == Some(seq) {
            self.round.control_acked = true;

            return None;
        }

        if self.round.padded != seq {
            return None;
        }

        let size = usize::from(len) + self.overhead;
        self.largest_confirmed = Some(size);

        tracing::trace!(local = %self.pair.0, remote = %self.pair.1, %size, "Size probe acknowledged");

        self.step += 1;
        if self.step == self.sizes().len() {
            return Some(Outcome::Measured(size));
        }

        self.rounds = 0;
        self.lost = 0;
        self.send_round(now, transmits);

        None
    }

    fn handle_timeout(
        &mut self,
        now: Timestamp,
        transmits: &mut VecDeque<Transmit>,
    ) -> Option<Outcome> {
        if now < self.round.deadline {
            return None;
        }

        if self.round.control_acked {
            self.lost += 1;
        }

        if self.lost == MAX_LOST {
            let Some(size) = self.largest_confirmed else {
                tracing::debug!(local = %self.pair.0, remote = %self.pair.1, "Base size probes of path MTU survey lost");

                return Some(Outcome::Abandoned);
            };

            return Some(Outcome::Measured(size));
        }

        if self.rounds == MAX_ROUNDS {
            tracing::debug!(local = %self.pair.0, remote = %self.pair.1, "Path too lossy for path MTU survey");

            return Some(Outcome::Abandoned);
        }

        self.send_round(now, transmits);

        None
    }

    /// The inner IP packet lengths probed, smallest first.
    ///
    /// Each is a multiple of 16, WireGuard's padding, so that the outer size is exact: the largest
    /// one under the targeted outer size, except for the hybrid handshake, which the probe must not
    /// undercut.
    fn sizes(&self) -> [usize; 4] {
        let floor = |outer: usize| (outer - self.overhead) / 16 * 16;

        [
            floor(BASE_SIZE),
            (HYBRID_INIT_LEN - WG_OVERHEAD).next_multiple_of(16),
            floor(1420),
            floor(1500),
        ]
    }

    fn send_round(&mut self, now: Timestamp, transmits: &mut VecDeque<Transmit>) {
        let sizes = self.sizes();
        let control = (self.step > 0).then(|| self.take_seq());
        let padded = self.take_seq();

        self.rounds += 1;
        self.round = Round {
            control,
            control_acked: control.is_none(),
            padded,
            deadline: now + ROUND_TIMEOUT,
        };

        let probes = control
            .map(|seq| (seq, sizes[0]))
            .into_iter()
            .chain([(padded, sizes[self.step])]);

        for (seq, len) in probes {
            transmits.push_back(Transmit {
                local: self.pair.0,
                remote: self.pair.1,
                message: Message::SizeProbe {
                    seq,
                    len: len as u16,
                },
            });
        }
    }

    fn take_seq(&mut self) -> u16 {
        let seq = self.next_seq;
        self.next_seq = self.next_seq.wrapping_add(1);

        seq
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOCAL: &str = "1.1.1.1:1";
    const REMOTE: &str = "2.2.2.2:2";

    #[test]
    fn size_probe_round_trips_at_its_length() {
        let probe = Message::SizeProbe { seq: 7, len: 1440 };

        let packet = probe.encode().unwrap();

        assert_eq!(packet.packet().len(), 1440);
        assert_eq!(Message::decode(&packet), Some(probe));
    }

    #[test]
    fn size_ack_round_trips() {
        let ack = Message::SizeAck { seq: 7, len: 1440 };

        assert_eq!(Message::decode(&ack.encode().unwrap()), Some(ack));
    }

    #[test]
    fn unknown_version_is_not_decoded() {
        let packet = ip_packet::make::oversized_udp6_packet(
            SRC,
            DST,
            PORT,
            PORT,
            &[SIZE_ACK, 2, 0, 7, 0, 1],
        )
        .unwrap();

        assert!(is_survey_traffic(&packet));
        assert_eq!(Message::decode(&packet), None);
    }

    #[test]
    fn sizes_hit_the_targeted_outer_sizes() {
        for (local, relayed, expected) in [
            ("1.1.1.1:1", false, [1276, 1372, 1420, 1500]),
            ("1.1.1.1:1", true, [1280, 1376, 1408, 1488]),
            ("[::1]:1", false, [1280, 1392, 1408, 1488]),
            ("[::1]:1", true, [1268, 1396, 1412, 1492]),
        ] {
            let survey = Survey::new(
                (local.parse().unwrap(), REMOTE.parse().unwrap()),
                relayed,
                Timestamp::UNIX_EPOCH,
                &mut VecDeque::new(),
            );

            assert_eq!(survey.sizes().map(|size| size + survey.overhead), expected);
        }
    }

    #[test]
    fn probe_is_acknowledged_on_the_pair_it_arrived_on() {
        let mut surveys = Surveys::new(false);

        surveys.handle_message(
            Message::SizeProbe { seq: 3, len: 1440 },
            pair(),
            Timestamp::UNIX_EPOCH,
        );

        assert_eq!(
            surveys.poll_transmit(),
            Some(Transmit {
                local: pair().0,
                remote: pair().1,
                message: Message::SizeAck { seq: 3, len: 1440 },
            })
        );
    }

    #[test]
    fn measures_the_largest_acknowledged_size() {
        let mut surveys = Surveys::new(true);
        let mut now = Timestamp::UNIX_EPOCH;
        surveys.on_path_validated(pair(), false, now);

        // The 1500-byte probe never arrives, everything smaller does.
        loop {
            for message in drain(&mut surveys) {
                let Message::SizeProbe { seq, len } = message else {
                    panic!("only size probes are sent");
                };
                if len < 1440 {
                    surveys.handle_message(Message::SizeAck { seq, len }, pair(), now);
                }
            }

            let Some(timeout) = surveys.poll_timeout() else {
                break;
            };
            now = timeout;
            surveys.handle_timeout(now);
        }

        assert_eq!(
            surveys.poll_measurement(),
            Some(Measured {
                local: pair().0,
                remote: pair().1,
                mtu: 1420
            })
        );
        assert_eq!(surveys.poll_timeout(), None);
    }

    #[test]
    fn survey_is_abandoned_after_three_lost_base_probes() {
        let mut surveys = Surveys::new(true);
        surveys.on_path_validated(pair(), false, Timestamp::UNIX_EPOCH);

        let mut sent = 0;
        while let Some(now) = surveys.poll_timeout() {
            sent += drain(&mut surveys).len();
            surveys.handle_timeout(now);
        }

        assert_eq!(sent, 3);
        assert_eq!(surveys.poll_measurement(), None);
    }

    #[test]
    fn unacknowledged_control_probes_do_not_count_as_lost() {
        let mut surveys = Surveys::new(true);
        let now = Timestamp::UNIX_EPOCH;
        surveys.on_path_validated(pair(), false, now);
        let [Message::SizeProbe { seq, len }] = drain(&mut surveys)[..] else {
            panic!("the first round sends one probe");
        };
        surveys.handle_message(Message::SizeAck { seq, len }, pair(), now);

        while let Some(now) = surveys.poll_timeout() {
            drain(&mut surveys);
            surveys.handle_timeout(now);
        }

        assert_eq!(surveys.poll_measurement(), None);
    }

    #[test]
    fn disabled_surveys_send_no_probes() {
        let mut surveys = Surveys::new(false);
        surveys.on_path_validated(pair(), false, Timestamp::UNIX_EPOCH);

        assert!(drain(&mut surveys).is_empty());
        assert_eq!(surveys.poll_timeout(), None);
    }

    #[test]
    fn removed_pair_is_surveyed_again() {
        let mut surveys = Surveys::new(true);
        surveys.on_path_validated(pair(), false, Timestamp::UNIX_EPOCH);
        drain(&mut surveys);

        surveys.remove_pairs(|_| false);
        surveys.on_path_validated(pair(), false, Timestamp::UNIX_EPOCH);

        assert_eq!(drain(&mut surveys).len(), 1);
    }

    fn pair() -> Pair {
        (LOCAL.parse().unwrap(), REMOTE.parse().unwrap())
    }

    fn drain(surveys: &mut Surveys) -> Vec<Message> {
        std::iter::from_fn(|| surveys.poll_transmit())
            .map(|transmit| transmit.message)
            .collect()
    }
}
