use std::{
    collections::{HashMap, hash_map::Entry},
    fmt,
    hash::Hash,
    net::{IpAddr, SocketAddr},
    time::Duration,
};

use fast_random_state::FastRandomState;
use ip_packet::Ecn;
use is::Candidate;
use itertools::Itertools as _;
use jiff::Timestamp;
use otel_instruments::Histogram;
use rand::{Rng, SeedableRng as _, rngs::StdRng, seq::IteratorRandom as _};
use relay_client_proto::{Allocation, CredentialUpdate, FreeReason};
use ringbuffer::{AllocRingBuffer, RingBuffer};
use smallvec::SmallVec;
use stun_codec::rfc5389::attributes::{Realm, Username};

use crate::{RelaySocket, Transmit};

/// How long we ignore a relay after freeing its allocation because of a failure.
const BLOCK_DURATION: Duration = Duration::from_secs(60);

pub(crate) struct Allocations<RId> {
    inner: HashMap<RId, Allocation, FastRandomState>,
    previous_relays_by_ip: AllocRingBuffer<IpAddr>,
    /// Relays we freed an allocation of because of a failure, and until when we ignore them.
    blocked: HashMap<RId, Timestamp, FastRandomState>,

    /// The most recent `now` we have seen, used as the end time of allocations dropped together with us.
    last_now: Timestamp,
    duration: Histogram<f64>,

    rng: StdRng,
}

impl<RId> Allocations<RId>
where
    RId: Eq + Hash + fmt::Display + Copy,
{
    pub(crate) fn new(rng: &mut impl Rng, now: Timestamp) -> Self {
        let mut seed = [0u8; 32];
        rng.fill_bytes(&mut seed);

        Self {
            inner: HashMap::default(),
            previous_relays_by_ip: AllocRingBuffer::with_capacity_power_of_2(6), // 64 entries
            blocked: HashMap::default(),
            last_now: now,
            duration: otel_instruments::relay_allocation_duration(),
            rng: StdRng::from_seed(seed),
        }
    }

    #[cfg(test)]
    pub(crate) fn for_test() -> Self {
        Self::new(&mut StdRng::seed_from_u64(0), Timestamp::UNIX_EPOCH)
    }

    /// Answers the pending BINDING request of the given relay, `rtt` after `sent_at`.
    #[cfg(test)]
    pub(crate) fn receive_binding_response(&mut self, id: &RId, rtt: Duration, sent_at: Timestamp) {
        use std::net::Ipv4Addr;
        use stun_codec::{
            Message, MessageClass,
            rfc5389::{attributes::XorMappedAddress, methods::BINDING},
        };

        let allocation = self.inner.get_mut(id).unwrap();
        let local = SocketAddr::from((Ipv4Addr::LOCALHOST, 33333));

        let request = allocation.poll_transmit().unwrap();
        let binding = relay_client_proto::decode(&request.payload)
            .unwrap()
            .unwrap();
        let mut response = Message::new(
            MessageClass::SuccessResponse,
            BINDING,
            binding.transaction_id(),
        );
        response.add_attribute(XorMappedAddress::new(local));
        allocation.handle_input(request.dst, local, response, sent_at + rtt);
    }

    /// Restarts every allocation in place, keeping the portal-issued credentials but
    /// re-running the TURN handshake from our new socket (see [`Allocation::restart`]).
    ///
    /// Used on a network reset: the credentials outlive the reset, so we re-allocate
    /// immediately instead of waiting for the portal to re-deliver the relay list. We also stop
    /// ignoring relays that failed us, as their failures may have been specific to the old network.
    pub(crate) fn restart(&mut self, now: Timestamp) {
        self.last_now = now;
        self.blocked.clear();

        let ids = self.inner.keys().copied().collect::<SmallVec<[RId; 2]>>();

        for id in ids {
            let mut seed = [0u8; 32];
            self.rng.fill_bytes(&mut seed);

            let Some(allocation) = self.inner.get_mut(&id) else {
                continue;
            };

            if allocation.has_credentials() {
                self.duration
                    .record(seconds_between(allocation.created_at(), now), &[]);
            }

            allocation.restart(now, seed);
        }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    pub(crate) fn get_by_id(&self, id: &RId) -> Option<&Allocation> {
        self.inner.get(id)
    }

    pub(crate) fn get_mut_by_id(&mut self, id: &RId) -> Option<&mut Allocation> {
        self.inner.get_mut(id)
    }

    pub(crate) fn get_mut_by_allocation(
        &mut self,
        addr: SocketAddr,
    ) -> Option<(RId, &mut Allocation)> {
        self.inner
            .iter_mut()
            .find_map(|(id, a)| a.has_socket(addr).then_some((*id, a)))
    }

    pub(crate) fn has_server(&self, socket: SocketAddr) -> bool {
        self.inner.values().any(|a| a.server().matches(socket))
    }

    pub(crate) fn host_candidates(&self) -> impl Iterator<Item = &Candidate> {
        self.inner.values().flat_map(|a| a.host_candidates())
    }

    pub(crate) fn get_mut_by_server(&mut self, socket: SocketAddr) -> MutAllocationRef<'_, RId> {
        self.inner
            .iter_mut()
            .find_map(|(id, a)| a.server().matches(socket).then_some((*id, a)))
            .map(|(id, a)| MutAllocationRef::Connected(id, a))
            .or_else(|| {
                self.previous_relays_by_ip
                    .contains(&socket.ip())
                    .then_some(MutAllocationRef::Disconnected)
            })
            .unwrap_or(MutAllocationRef::Unknown)
    }

    pub(crate) fn candidates_for_relay(
        &self,
        id: &RId,
    ) -> impl Iterator<Item = Candidate> + use<RId> {
        let shared_candidates = self.shared_candidates();
        let relay_candidates = self
            .get_by_id(id)
            .into_iter()
            .flat_map(|allocation| allocation.current_relay_candidates());

        // Candidates with a higher priority are better, therefore: Reverse the ordering by priority.
        shared_candidates
            .chain(relay_candidates)
            .sorted_by_key(|c| c.prio())
            .rev()
    }

    pub(crate) fn remove_by_id(&mut self, id: &RId, now: Timestamp) -> Option<Allocation> {
        self.last_now = now;

        let allocation = self.inner.remove(id)?;

        self.duration
            .record(seconds_between(allocation.created_at(), now), &[]);

        self.previous_relays_by_ip
            .extend(server_addresses(&allocation));

        Some(allocation)
    }

    pub(crate) fn upsert(
        &mut self,
        rid: RId,
        server: RelaySocket,
        username: Username,
        password: String,
        realm: Realm,
        now: Timestamp,
    ) -> UpsertResult {
        self.last_now = now;

        if self.blocked.get(&rid).is_some_and(|until| now < *until) {
            return UpsertResult::Blocked;
        }
        self.blocked.remove(&rid);

        match self.inner.entry(rid) {
            Entry::Vacant(v) => {
                let mut seed = [0u8; 32];
                self.rng.fill_bytes(&mut seed);

                v.insert(Allocation::new(
                    server, username, password, realm, now, seed,
                ));

                UpsertResult::Added
            }
            Entry::Occupied(mut o) if o.get().matches_socket(&server) => {
                match o
                    .get_mut()
                    .update_credentials(username, password, realm, now)
                {
                    CredentialUpdate::Changed => UpsertResult::UpdatedCredentials,
                    CredentialUpdate::Unchanged => UpsertResult::Unchanged,
                }
            }
            Entry::Occupied(mut o) => {
                let mut seed = [0u8; 32];
                self.rng.fill_bytes(&mut seed);

                let previous = o.insert(Allocation::new(
                    server, username, password, realm, now, seed,
                ));

                self.duration
                    .record(seconds_between(previous.created_at(), now), &[]);
                self.previous_relays_by_ip
                    .extend(server_addresses(&previous));

                UpsertResult::Replaced(previous)
            }
        }
    }

    /// Sample a relay for a new connection, biased towards low RTT.
    ///
    /// We compute an inclusion threshold from the observed RTT distribution
    /// (see [`inclusion_threshold`]) and uniformly sample among the relays at
    /// or below it. Allocations without an RTT measurement are skipped: we
    /// don't know whether they are healthy yet.
    pub(crate) fn sample(&mut self) -> Option<RId> {
        let candidates = self
            .inner
            .iter()
            .filter_map(|(id, a)| Some((*id, a.rtt()?)))
            .collect::<SmallVec<[_; 8]>>();

        let rtts = candidates
            .iter()
            .map(|(_, rtt)| *rtt)
            .collect::<SmallVec<[_; 8]>>();
        let threshold = inclusion_threshold(&rtts)?;

        candidates
            .iter()
            .filter(|(_, rtt)| *rtt <= threshold)
            .choose(&mut self.rng)
            .map(|(id, _)| *id)
    }

    pub(crate) fn poll_timeout(&mut self) -> Option<Timestamp> {
        self.inner
            .values_mut()
            .filter_map(|a| a.poll_timeout())
            .min()
    }

    /// The relays we currently ignore.
    pub(crate) fn blocked(&self, now: Timestamp) -> impl Iterator<Item = RId> + '_ {
        self.blocked
            .iter()
            .filter(move |(_, until)| now < **until)
            .map(|(rid, _)| *rid)
    }

    pub(crate) fn poll_event(&mut self) -> Option<(RId, relay_client_proto::Event)> {
        self.inner
            .iter_mut()
            .filter_map(|(id, a)| Some((*id, a.poll_event()?)))
            .next()
    }

    pub(crate) fn handle_timeout(&mut self, now: Timestamp) {
        self.last_now = now;

        for allocation in self.inner.values_mut() {
            allocation.handle_timeout(now);
        }
    }

    pub(crate) fn poll_transmit(&mut self) -> Option<Transmit> {
        let transmit = self
            .inner
            .values_mut()
            .filter_map(Allocation::poll_transmit)
            .next()?;

        Some(Transmit {
            src: None,
            dst: transmit.dst,
            payload: transmit.payload,
            ecn: Ecn::NonEct,
        })
    }

    /// Performs garbage-collection across all our allocations.
    pub(crate) fn gc(&mut self, now: Timestamp) -> Gc<RId> {
        self.last_now = now;

        let removed = self
            .inner
            .extract_if(|rid, allocation| match allocation.can_be_freed() {
                Some(e) => {
                    tracing::info!(%rid, "Disconnecting from relay; {e}");
                    self.duration.record(
                        seconds_between(allocation.created_at(), now),
                        &[otel_attributes::error_type(e)],
                    );

                    self.previous_relays_by_ip
                        .extend(server_addresses(allocation));

                    match e {
                        FreeReason::AuthenticationError
                        | FreeReason::ProtocolFailure
                        | FreeReason::UnhandledResponse
                        | FreeReason::AllocationQuotaReached => {
                            self.blocked.insert(*rid, now + BLOCK_DURATION);
                        }
                        FreeReason::NoResponseReceived => {}
                    }

                    true
                }
                None => false,
            })
            .map(|(rid, _)| rid)
            .collect::<SmallVec<[_; 2]>>(); // Typically, we are only connected to 2 relays. Using a `SmallVec` here avoids allocations.

        Gc {
            removed_last: !removed.is_empty() && self.inner.is_empty(),
            removed,
        }
    }

    fn shared_candidates(&self) -> impl Iterator<Item = Candidate> {
        self.inner
            .values()
            .flat_map(|allocation| allocation.host_and_server_reflexive_candidates())
            .unique()
    }
}

impl<RId> Drop for Allocations<RId> {
    fn drop(&mut self) {
        for allocation in self.inner.values() {
            self.duration
                .record(seconds_between(allocation.created_at(), self.last_now), &[]);
        }
    }
}

pub(crate) enum MutAllocationRef<'a, RId> {
    Unknown,
    Disconnected,
    Connected(RId, &'a mut Allocation),
}

/// Maximum RTT (inclusive) for a relay to be considered when sampling.
///
/// For 1-2 relays, MAD-based outlier detection degenerates (with two
/// samples the median sits exactly between them and MAD = gap/2, so neither is
/// ever an outlier). For those small-N cases we fall back to a relative
/// tolerance from the leader. For 3+ relays we use the standard `median + 3·MAD`
/// outlier rule, which adapts to whatever spread the data shows.
fn inclusion_threshold(rtts: &[Duration]) -> Option<Duration> {
    let min = rtts.iter().copied().min()?;

    if rtts.len() <= 2 {
        // Include relays within 1.5x of the leader.
        return Some(min * 3 / 2);
    }

    let mut sorted = rtts.iter().copied().collect::<SmallVec<[_; 8]>>();
    sorted.sort();
    let med = median(&sorted);

    let mut deviations = sorted
        .iter()
        .map(|r| r.abs_diff(med))
        .collect::<SmallVec<[_; 8]>>();
    deviations.sort();
    // Floor the MAD so that tightly-clustered relays don't collapse the
    // threshold to a sub-millisecond window. A relay that is only a few ms
    // slower than the leader should still be eligible.
    let mad = median(&deviations).max(MAD_FLOOR);

    Some(med + 3 * mad)
}

/// Minimum effective MAD used when computing the inclusion threshold.
const MAD_FLOOR: Duration = Duration::from_millis(2);

/// Median of a sorted slice.
///
/// For even-length slices, returns the average of the two middle elements.
fn median(sorted: &[Duration]) -> Duration {
    let n = sorted.len();

    if n.is_multiple_of(2) {
        (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    } else {
        sorted[n / 2]
    }
}

fn seconds_between(start: Timestamp, end: Timestamp) -> f64 {
    end.duration_since(start).as_secs_f64().max(0.0)
}

fn server_addresses(allocation: &Allocation) -> impl Iterator<Item = IpAddr> {
    std::iter::empty()
        .chain(
            allocation
                .server()
                .as_v4()
                .map(|s| s.ip())
                .copied()
                .map(IpAddr::from),
        )
        .chain(
            allocation
                .server()
                .as_v6()
                .map(|s| s.ip())
                .copied()
                .map(IpAddr::from),
        )
}

pub(crate) enum UpsertResult {
    Added,
    UpdatedCredentials,
    Unchanged,
    Blocked,
    Replaced(Allocation),
}

/// The outcome of [`Allocations::gc`].
pub(crate) struct Gc<RId> {
    /// The removed allocations.
    pub(crate) removed: SmallVec<[RId; 2]>,
    /// Whether we removed the last remaining allocation.
    pub(crate) removed_last: bool,
}

#[cfg(test)]
mod tests {
    use std::net::{Ipv4Addr, SocketAddrV4};

    use stun_codec::{
        Message, MessageClass,
        rfc5389::{
            attributes::{ErrorCode, MessageIntegrity},
            errors::ServerError,
        },
        rfc5766::methods::ALLOCATE,
    };

    use super::*;

    const T0: Timestamp = Timestamp::UNIX_EPOCH;

    #[test]
    fn manual_remove_remembers_address() {
        let mut allocations = Allocations::for_test();
        allocations.upsert(
            1,
            RelaySocket::from(SERVER_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );

        allocations.remove_by_id(&1, T0);

        assert!(matches!(
            allocations.get_mut_by_server(SERVER_V4),
            MutAllocationRef::Disconnected
        ));
    }

    #[test]
    fn restart_keeps_allocation_and_re_handshakes() {
        let mut allocations = Allocations::for_test();
        allocations.upsert(
            1,
            RelaySocket::from(SERVER_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );
        // Drain the initial handshake so a fresh one is observable after the restart.
        while allocations.poll_transmit().is_some() {}

        allocations.restart(T0);

        // The allocation is kept (still Connected on the same server), not dropped, ...
        assert!(matches!(
            allocations.get_mut_by_server(SERVER_V4),
            MutAllocationRef::Connected(..)
        ));
        // ... and it re-runs the TURN handshake from scratch.
        assert!(allocations.poll_transmit().is_some());
    }

    #[test]
    fn replace_by_address_remembers_address() {
        let mut allocations = Allocations::for_test();
        allocations.upsert(
            1,
            RelaySocket::from(SERVER_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );

        allocations.upsert(
            1,
            RelaySocket::from(SERVER2_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );

        assert!(matches!(
            allocations.get_mut_by_server(SERVER_V4),
            MutAllocationRef::Disconnected
        ));
    }

    #[test]
    fn gc_reports_removal_of_last_allocation() {
        let mut allocations = Allocations::for_test();
        allocations.upsert(
            1,
            RelaySocket::from(SERVER_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );

        let now = fail_allocations(&mut allocations, T0);
        let gc = allocations.gc(now);

        assert_eq!(gc.removed.as_slice(), &[1]);
        assert!(gc.removed_last);
    }

    #[test]
    fn gc_does_not_report_last_removal_if_allocations_remain() {
        let mut allocations = Allocations::for_test();
        allocations.upsert(
            1,
            RelaySocket::from(SERVER_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );

        let now = fail_allocations(&mut allocations, T0);
        allocations.upsert(
            2,
            RelaySocket::from(SERVER2_V4),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            now,
        );
        let gc = allocations.gc(now);

        assert_eq!(gc.removed.as_slice(), &[1]);
        assert!(!gc.removed_last);
    }

    #[test]
    fn ignores_failed_relay_until_block_expires() {
        let mut allocations = Allocations::for_test();
        upsert(&mut allocations, 1, SERVER_V4, T0);

        reject_allocation(&mut allocations, 1, T0);
        allocations.gc(T0);

        assert_eq!(allocations.blocked(T0).collect::<Vec<_>>(), [1]);
        assert!(matches!(
            upsert(&mut allocations, 1, SERVER_V4, T0 + Duration::from_secs(59)),
            UpsertResult::Blocked
        ));
        assert!(matches!(
            upsert(&mut allocations, 1, SERVER_V4, T0 + BLOCK_DURATION),
            UpsertResult::Added
        ));
    }

    #[test]
    fn reports_updated_credentials_only_when_they_change() {
        let mut allocations = Allocations::for_test();
        upsert(&mut allocations, 1, SERVER_V4, T0);

        assert!(matches!(
            upsert(&mut allocations, 1, SERVER_V4, T0),
            UpsertResult::Unchanged
        ));

        assert!(matches!(
            allocations.upsert(
                1,
                RelaySocket::from(SERVER_V4),
                Username::new("test".to_owned()).unwrap(),
                "password".to_owned(),
                Realm::new("new-realm".to_owned()).unwrap(),
                T0,
            ),
            UpsertResult::UpdatedCredentials
        ));
    }

    #[test]
    fn does_not_block_unresponsive_relay() {
        let mut allocations = Allocations::for_test();
        upsert(&mut allocations, 1, SERVER_V4, T0);

        let now = fail_allocations(&mut allocations, T0);
        allocations.gc(now);

        assert!(matches!(
            upsert(&mut allocations, 1, SERVER_V4, now),
            UpsertResult::Added
        ));
    }

    #[test]
    fn restart_unblocks_relays() {
        let mut allocations = Allocations::for_test();
        upsert(&mut allocations, 1, SERVER_V4, T0);

        reject_allocation(&mut allocations, 1, T0);
        allocations.gc(T0);
        allocations.restart(T0);

        assert!(matches!(
            upsert(&mut allocations, 1, SERVER_V4, T0),
            UpsertResult::Added
        ));
    }

    fn upsert(
        allocations: &mut Allocations<u64>,
        rid: u64,
        server: SocketAddr,
        now: Timestamp,
    ) -> UpsertResult {
        allocations.upsert(
            rid,
            RelaySocket::from(server),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            now,
        )
    }

    /// Rejects the allocation's ALLOCATE request with an unhandled error.
    fn reject_allocation(allocations: &mut Allocations<u64>, rid: u64, now: Timestamp) {
        allocations.receive_binding_response(&rid, Duration::ZERO, now);

        let allocation = allocations.get_mut_by_id(&rid).unwrap();
        let local = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 33333));

        let allocate = relay_client_proto::decode(&allocation.poll_transmit().unwrap().payload)
            .unwrap()
            .unwrap();
        let mut response = Message::new(
            MessageClass::ErrorResponse,
            ALLOCATE,
            allocate.transaction_id(),
        );
        response.add_attribute(ErrorCode::from(ServerError));
        // The allocation only accepts responses that are signed with the credentials from `upsert`.
        let integrity = MessageIntegrity::new_long_term_credential(
            &response,
            &Username::new("test".to_owned()).unwrap(),
            &Realm::new("firezone".to_owned()).unwrap(),
            "password",
        )
        .unwrap();
        response.add_attribute(integrity);
        allocation.handle_input(SERVER_V4, local, response, now);
    }

    /// Advances time without ever answering the relays, failing all current allocations.
    fn fail_allocations(allocations: &mut Allocations<u64>, mut now: Timestamp) -> Timestamp {
        for _ in 0..60 {
            now += Duration::from_secs(1);
            allocations.handle_timeout(now);

            while allocations.poll_transmit().is_some() {}
            while allocations.poll_event().is_some() {}
        }

        now
    }

    #[test]
    fn inclusion_threshold_falls_back_to_relative_for_small_n() {
        // n=1: just the single relay; threshold is 1.5x its RTT.
        assert_eq!(inclusion_threshold(&[ms(40)]), Some(ms(60)));

        // n=2: 1.5x of the leader.
        assert_eq!(inclusion_threshold(&[ms(40), ms(60)]), Some(ms(60)));
    }

    #[test]
    fn inclusion_threshold_uses_mad_for_three_or_more_relays() {
        // Tightly clustered: median=35, MAD=5, threshold=50; all kept.
        assert_eq!(inclusion_threshold(&[ms(30), ms(35), ms(40)]), Some(ms(50)));

        // One clear outlier: median=35, MAD=5, threshold=50; 200ms excluded.
        assert_eq!(
            inclusion_threshold(&[ms(30), ms(35), ms(200)]),
            Some(ms(50))
        );

        // Many fast + one slow: outlier identified.
        let threshold = inclusion_threshold(&[ms(30), ms(32), ms(35), ms(40), ms(200)]).unwrap();
        assert!(threshold < ms(100));
        assert!(threshold >= ms(40));
    }

    #[test]
    fn inclusion_threshold_floors_mad_so_tightly_clustered_relays_stay_in() {
        // sorted = [30, 30, 30, 31] ⇒ median = 30, deviations = [0, 0, 0, 1].
        // Raw MAD = 0, but the 2ms floor lifts the threshold to 30 + 3*2 = 36ms,
        // keeping the 31ms relay in the pool.
        assert_eq!(
            inclusion_threshold(&[ms(30), ms(30), ms(30), ms(31)]),
            Some(ms(36))
        );
    }

    #[test]
    fn inclusion_threshold_averages_two_middle_elements_for_even_n() {
        // n=4 sorted = [30, 40, 50, 60]
        // median = (40 + 50) / 2 = 45
        // deviations from 45 = [15, 5, 5, 15] sorted = [5, 5, 15, 15]
        // MAD = (5 + 15) / 2 = 10
        // threshold = 45 + 3 * 10 = 75
        assert_eq!(
            inclusion_threshold(&[ms(30), ms(40), ms(50), ms(60)]),
            Some(ms(75))
        );
    }

    #[test]
    fn sample_excludes_outlier_relay_among_many_fast_ones() {
        let mut allocations = Allocations::for_test();

        for (rid, port, rtt_ms) in [
            (1u32, 11111u16, 30),
            (2, 22222, 32),
            (3, 33333, 35),
            (4, 44444, 40),
            (5, 55555, 200),
        ] {
            allocations.upsert(
                rid,
                RelaySocket::from(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port)),
                Username::new("test".to_owned()).unwrap(),
                "password".to_owned(),
                Realm::new("firezone".to_owned()).unwrap(),
                T0,
            );
            allocations.receive_binding_response(&rid, Duration::from_millis(rtt_ms), T0);
        }
        for _ in 0..1000 {
            let rid = allocations.sample().unwrap();
            assert_ne!(rid, 5, "outlier relay must not be selected");
        }
    }

    #[test]
    fn sample_distributes_load_across_similar_rtt_relays() {
        let mut allocations = Allocations::for_test();

        // 1ms apart: both relays should be picked roughly equally (uniform within bucket).
        for (rid, port, rtt_ms) in [(1u32, 11111u16, 30), (2, 22222, 31)] {
            allocations.upsert(
                rid,
                RelaySocket::from(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port)),
                Username::new("test".to_owned()).unwrap(),
                "password".to_owned(),
                Realm::new("firezone".to_owned()).unwrap(),
                T0,
            );
            allocations.receive_binding_response(&rid, Duration::from_millis(rtt_ms), T0);
        }
        let mut counts = [0u32; 2];

        for _ in 0..10_000 {
            let rid = allocations.sample().unwrap();
            counts[(rid - 1) as usize] += 1;
        }

        let ratio = counts[0] as f64 / counts[1] as f64;
        assert!(
            (0.9..=1.1).contains(&ratio),
            "expected near-even split, got ratio {ratio}"
        );
    }

    #[test]
    fn sample_excludes_n2_relay_when_much_slower() {
        let mut allocations = Allocations::for_test();

        // 30ms vs 200ms with n=2 ⇒ 200ms is 6.7x the leader, well outside 1.5x.
        for (rid, port, rtt_ms) in [(1u32, 11111u16, 30), (2, 22222, 200)] {
            allocations.upsert(
                rid,
                RelaySocket::from(SocketAddrV4::new(Ipv4Addr::LOCALHOST, port)),
                Username::new("test".to_owned()).unwrap(),
                "password".to_owned(),
                Realm::new("firezone".to_owned()).unwrap(),
                T0,
            );
            allocations.receive_binding_response(&rid, Duration::from_millis(rtt_ms), T0);
        }
        for _ in 0..100 {
            let rid = allocations.sample().unwrap();
            assert_eq!(rid, 1);
        }
    }

    #[test]
    fn sample_falls_back_to_only_remaining_relay_even_if_high_rtt() {
        let mut allocations = Allocations::for_test();

        allocations.upsert(
            1,
            RelaySocket::from(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 11111)),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );
        allocations.receive_binding_response(&1, Duration::from_millis(500), T0);
        let rid = allocations.sample().unwrap();
        assert_eq!(rid, 1);
    }

    #[test]
    fn sample_excludes_allocations_without_rtt() {
        let mut allocations = Allocations::for_test();

        allocations.upsert(
            1,
            RelaySocket::from(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 11111)),
            Username::new("test".to_owned()).unwrap(),
            "password".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            T0,
        );
        assert_eq!(allocations.get_by_id(&1).unwrap().rtt(), None);
        assert!(allocations.sample().is_none());
    }

    const SERVER_V4: SocketAddr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 11111));
    const SERVER2_V4: SocketAddr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 22222));

    fn ms(n: u64) -> Duration {
        Duration::from_millis(n)
    }
}
