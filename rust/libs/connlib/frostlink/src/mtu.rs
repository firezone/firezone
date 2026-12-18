//! A survey of how large a packet the primary path carries.
//!
//! It only reports a measurement and never influences path selection. Each attempt sends a padded
//! probe together with an unpadded control probe; the padded one counts as lost only if the
//! control was answered, so general loss is not mistaken for a size limit. The first padded probe
//! fits through any path and asks the peer whether it answers larger ones at all.

use jiff::Timestamp;
use std::collections::VecDeque;
use std::net::SocketAddr;
use std::time::Duration;

use ip_packet::{DATA_CHANNEL_OVERHEAD, WG_OVERHEAD};

use crate::event::{Payload, Transmit};
use crate::icmpv6::{Probe, build_echo_request, build_padded_echo_request};

/// How long an attempt waits for its replies.
const ATTEMPT_TIMEOUT: Duration = Duration::from_secs(2);
/// Lost padded probes after which a size counts as not carried by the path.
const MAX_LOST: u8 = 3;
/// Attempts per size after which the survey gives up on a lossy path.
const MAX_ATTEMPTS: u8 = 6;

/// The largest packet any path carries.
const BASE_SIZE: usize = 1280;
/// A WireGuard handshake initiation carrying an ML-KEM-768 encapsulation key.
const HYBRID_INIT_LEN: usize = 148 + 1184;

pub(crate) struct Survey {
    pub(crate) pair: (SocketAddr, SocketAddr),
    pub(crate) id: u16,
    /// What the path adds to an inner IP packet: the outer IP and UDP headers, channel data if
    /// relayed and WireGuard.
    overhead: usize,
    /// Index into [`Self::steps`]; `0` is the base probe asking whether the peer answers padded ones.
    step: usize,
    largest_confirmed: Option<usize>,
    attempt: Attempt,
    attempts: u8,
    lost: u8,
    next_seq: u16,
}

struct Attempt {
    control_seq: u16,
    padded_seq: u16,
    control_answered: bool,
    deadline: Timestamp,
}

pub(crate) enum Outcome {
    /// The largest outer IP packet confirmed to cross the path.
    Measured(usize),
    /// The peer does not answer padded probes or the path is too lossy to tell.
    Abandoned,
}

impl Survey {
    pub(crate) fn new(
        pair: (SocketAddr, SocketAddr),
        relayed: bool,
        id: u16,
        now: Timestamp,
        transmits: &mut VecDeque<Transmit>,
    ) -> Self {
        let ip_header = if pair.0.is_ipv4() { 20 } else { 40 };
        let channel_data = if relayed { DATA_CHANNEL_OVERHEAD } else { 0 };

        let mut survey = Self {
            pair,
            id,
            overhead: ip_header + 8 + channel_data + WG_OVERHEAD,
            step: 0,
            largest_confirmed: None,
            attempt: Attempt {
                control_seq: 0,
                padded_seq: 0,
                control_answered: false,
                deadline: now,
            },
            attempts: 0,
            lost: 0,
            next_seq: 0,
        };
        survey.send_attempt(now, transmits);

        survey
    }

    pub(crate) fn poll_timeout(&self) -> Timestamp {
        self.attempt.deadline
    }

    pub(crate) fn handle_timeout(
        &mut self,
        now: Timestamp,
        transmits: &mut VecDeque<Transmit>,
    ) -> Option<Outcome> {
        if now < self.attempt.deadline {
            return None;
        }

        if self.attempt.control_answered {
            self.lost += 1;
        }

        if self.lost == MAX_LOST {
            tracing::debug!(local = %self.pair.0, remote = %self.pair.1, size = self.outer_size(self.step), "Path MTU probe lost");

            return Some(match self.largest_confirmed {
                Some(size) => Outcome::Measured(size),
                None => Outcome::Abandoned,
            });
        }

        if self.attempts == MAX_ATTEMPTS {
            tracing::debug!(local = %self.pair.0, remote = %self.pair.1, "Path too lossy for path MTU survey");

            return Some(Outcome::Abandoned);
        }

        self.send_attempt(now, transmits);

        None
    }

    pub(crate) fn handle_reply(
        &mut self,
        probe: Probe,
        now: Timestamp,
        transmits: &mut VecDeque<Transmit>,
    ) -> Option<Outcome> {
        if probe.seq == self.attempt.control_seq {
            self.attempt.control_answered = true;

            return None;
        }

        if probe.seq != self.attempt.padded_seq {
            return None;
        }

        if !probe.padded {
            tracing::debug!(local = %self.pair.0, remote = %self.pair.1, "Peer does not answer path MTU probes");

            return Some(Outcome::Abandoned);
        }

        let size = self.outer_size(self.step);
        self.largest_confirmed = Some(size);

        tracing::trace!(local = %self.pair.0, remote = %self.pair.1, %size, "Path MTU probe answered");

        self.step += 1;
        if self.step == self.steps().len() {
            return Some(Outcome::Measured(size));
        }

        self.attempts = 0;
        self.lost = 0;
        self.send_attempt(now, transmits);

        None
    }

    /// The inner packet lengths probed, smallest first.
    ///
    /// Each is a multiple of 16, WireGuard's padding, so that the outer size is exact: the
    /// largest one under the targeted outer size, except for the hybrid handshake, which the
    /// probe must not undercut.
    fn steps(&self) -> [usize; 4] {
        let floor = |outer: usize| (outer - self.overhead) / 16 * 16;

        [
            floor(BASE_SIZE),
            (HYBRID_INIT_LEN - WG_OVERHEAD).next_multiple_of(16),
            floor(1420),
            floor(1500),
        ]
    }

    fn outer_size(&self, step: usize) -> usize {
        self.steps()[step] + self.overhead
    }

    fn send_attempt(&mut self, now: Timestamp, transmits: &mut VecDeque<Transmit>) {
        let control_seq = self.next_seq;
        let padded_seq = self.next_seq.wrapping_add(1);
        self.next_seq = self.next_seq.wrapping_add(2);

        self.attempts += 1;
        self.attempt = Attempt {
            control_seq,
            padded_seq,
            control_answered: false,
            deadline: now + ATTEMPT_TIMEOUT,
        };

        let (local, remote) = self.pair;

        transmits.push_back(Transmit {
            local,
            remote,
            payload: Payload::ProbeRequest(Box::new(build_echo_request(self.id, control_seq))),
        });
        transmits.push_back(Transmit {
            local,
            remote,
            payload: Payload::ProbeRequest(Box::new(build_padded_echo_request(
                self.id,
                padded_seq,
                self.steps()[self.step],
            ))),
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::icmpv6::{Echo, build_echo_reply};

    #[test]
    fn steps_hit_the_targeted_outer_sizes() {
        for (local, relayed, expected) in [
            ("1.1.1.1:1", false, [1276, 1372, 1420, 1500]),
            ("1.1.1.1:1", true, [1280, 1376, 1408, 1488]),
            ("[::1]:1", false, [1280, 1392, 1408, 1488]),
            ("[::1]:1", true, [1268, 1396, 1412, 1492]),
        ] {
            let (survey, _) = survey(local, relayed);

            assert_eq!([0, 1, 2, 3].map(|step| survey.outer_size(step)), expected);
        }
    }

    #[test]
    fn measures_the_largest_answered_size() {
        let (mut survey, mut transmits) = survey("1.1.1.1:1", false);
        let now = Timestamp::UNIX_EPOCH;

        for _ in 0..3 {
            let (_, padded) = answer(&mut transmits);
            assert!(survey.handle_reply(padded, now, &mut transmits).is_none());
        }

        // The 1500-byte probe is never answered while the control probe is.
        for _ in 0..MAX_LOST {
            let (control, _) = answer(&mut transmits);
            survey.handle_reply(control, now, &mut transmits);
            let deadline = survey.poll_timeout();

            if let Some(Outcome::Measured(size)) = survey.handle_timeout(deadline, &mut transmits) {
                assert_eq!(size, 1420);
                return;
            }
        }

        panic!("survey did not finish");
    }

    #[test]
    fn unanswered_control_probes_do_not_count_as_lost() {
        let (mut survey, mut transmits) = survey("1.1.1.1:1", false);

        for _ in 1..MAX_ATTEMPTS {
            transmits.clear();
            let deadline = survey.poll_timeout();

            assert!(survey.handle_timeout(deadline, &mut transmits).is_none());
        }

        let deadline = survey.poll_timeout();
        assert!(matches!(
            survey.handle_timeout(deadline, &mut transmits),
            Some(Outcome::Abandoned)
        ));
    }

    #[test]
    fn peer_without_marker_is_abandoned() {
        let (mut survey, mut transmits) = survey("1.1.1.1:1", false);
        let (_, mut padded) = answer(&mut transmits);
        padded.padded = false;

        assert!(matches!(
            survey.handle_reply(padded, Timestamp::UNIX_EPOCH, &mut transmits),
            Some(Outcome::Abandoned)
        ));
    }

    fn survey(local: &str, relayed: bool) -> (Survey, VecDeque<Transmit>) {
        let remote = if local.starts_with('[') {
            "[::2]:2"
        } else {
            "2.2.2.2:2"
        };
        let mut transmits = VecDeque::new();
        let survey = Survey::new(
            (local.parse().unwrap(), remote.parse().unwrap()),
            relayed,
            7,
            Timestamp::UNIX_EPOCH,
            &mut transmits,
        );

        (survey, transmits)
    }

    /// Answers the queued control and padded probe.
    fn answer(transmits: &mut VecDeque<Transmit>) -> (Probe, Probe) {
        let replies = transmits
            .drain(..)
            .map(|transmit| {
                let Payload::ProbeRequest(request) = transmit.payload else {
                    panic!("only probe requests are sent");
                };
                let request = Probe::try_parse(&request).unwrap();
                assert_eq!(request.kind, Echo::Request);

                Probe::try_parse(&build_echo_reply(request.id, request.seq, request.padded))
                    .unwrap()
            })
            .collect::<Vec<_>>();

        let [control, padded] = replies[..] else {
            panic!("an attempt sends two probes");
        };
        assert!(!control.padded);

        (control, padded)
    }
}
