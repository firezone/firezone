use std::{
    collections::{BTreeSet, HashMap, VecDeque},
    fmt,
    hash::Hash,
    iter, mem,
    net::SocketAddr,
    time::Duration,
};

use anyhow::{Context as _, Result, bail};
use deadline_map::{DeadlineMap, PollTimeout};
use fast_random_state::FastRandomState;
use ip_packet::IpPacket;
use is::stun::{StunMessage, TransId};
use jiff::{SignedDuration, Timestamp};

use crate::{
    Event,
    node::{
        Connection, ConnectionState, Transmit, allocations::Allocations,
        inflight_stun_requests::InflightStunRequests,
    },
};

/// How long a closed connection waits until it can encrypt its goodbye; matches WireGuard's handshake timeout.
const GOODBYE_TIMEOUT: Duration = Duration::from_secs(5);

pub struct Connections<TId, RId> {
    established: DeadlineMap<TId, Connection<RId>>,
    /// Whether an indexed connection had no relay.
    missing_relay: bool,
    /// Failed connections, as found when indexing them.
    failed: Vec<TId>,
    /// Closed connections waiting to send their goodbye; they stay in the index maps below.
    closing: HashMap<TId, (Connection<RId>, Goodbye), FastRandomState>,

    established_by_tunnel_id: HashMap<sanstun::TunnelId, TId, FastRandomState>,
    established_by_local_ufrag: HashMap<String, TId, FastRandomState>,
    validated_paths: ValidatedPaths<TId>,
    contested_addresses: opentelemetry::metrics::Counter<u64>,

    disconnected_ids: HashMap<TId, Timestamp, FastRandomState>,
    disconnected_public_keys: HashMap<[u8; 32], Timestamp, FastRandomState>,
    disconnected_tunnel_ids: HashMap<sanstun::TunnelId, Timestamp, FastRandomState>,
    disconnected_ufrags: HashMap<String, Timestamp, FastRandomState>,
}

/// The Frostlink connections that validated a path to each remote socket.
pub(crate) struct ValidatedPaths<TId> {
    by_remote: HashMap<SocketAddr, BTreeSet<TId>, FastRandomState>,
    /// Remotes that became contested since the last [`ValidatedPaths::drain_contested`].
    contested: Vec<SocketAddr>,
}

impl<TId> Default for ValidatedPaths<TId> {
    fn default() -> Self {
        Self {
            by_remote: Default::default(),
            contested: Vec::new(),
        }
    }
}

impl<TId> ValidatedPaths<TId>
where
    TId: Ord,
{
    pub(crate) fn insert(&mut self, id: TId, remote: SocketAddr) {
        let ids = self.by_remote.entry(remote).or_default();

        if ids.insert(id) && ids.len() >= 2 {
            self.contested.push(remote);
        }
    }

    /// Whether several connections validated a path to `remote`: a NAT then delivers what we send
    /// there to whichever device sent last, so we only reply to what arrives from it.
    pub(crate) fn is_contested(&self, remote: SocketAddr) -> bool {
        self.by_remote
            .get(&remote)
            .is_some_and(|ids| ids.len() >= 2)
    }

    fn drain_contested(&mut self) -> impl Iterator<Item = SocketAddr> + '_ {
        self.contested.drain(..)
    }

    fn remove(&mut self, id: &TId) {
        for ids in self.by_remote.values_mut() {
            ids.remove(id);
        }
        for _ in self.by_remote.extract_if(|_, ids| ids.is_empty()) {}
    }

    fn clear(&mut self) {
        self.by_remote.clear();
        self.contested.clear();
    }
}

impl<TId, RId> Default for Connections<TId, RId> {
    fn default() -> Self {
        Self {
            established: Default::default(),
            missing_relay: false,
            failed: Default::default(),
            closing: Default::default(),
            established_by_tunnel_id: Default::default(),
            established_by_local_ufrag: Default::default(),
            validated_paths: Default::default(),
            contested_addresses: otel_instruments::contested_addresses(),
            disconnected_ids: Default::default(),
            disconnected_public_keys: Default::default(),
            disconnected_tunnel_ids: Default::default(),
            disconnected_ufrags: Default::default(),
        }
    }
}

impl<TId, RId> Connections<TId, RId>
where
    TId: Eq + Hash + Copy + Ord + fmt::Display,
    RId: Copy + Eq + Hash + PartialEq + Ord + fmt::Debug + fmt::Display,
{
    const RECENT_DISCONNECT_TIMEOUT: SignedDuration = SignedDuration::from_secs(5);

    pub(crate) fn remove_established(
        &mut self,
        id: &TId,
        now: Timestamp,
    ) -> Option<Connection<RId>> {
        let connection = self
            .established
            .remove(id)
            .or_else(|| self.closing.remove(id).map(|(c, _)| c))?;

        self.established_by_tunnel_id
            .remove(&connection.tunnel.id());
        if let Some(ufrag) = connection.agent.local_ufrag() {
            self.established_by_local_ufrag.remove(ufrag);
        }
        self.validated_paths.remove(id);

        self.disconnected_ids.insert(*id, now);
        self.disconnected_public_keys
            .insert(connection.tunnel.remote_static_public().to_bytes(), now);
        self.disconnected_tunnel_ids
            .insert(connection.tunnel.id(), now);
        if let Some(ufrag) = connection.agent.local_ufrag() {
            self.disconnected_ufrags.insert(ufrag.to_owned(), now);
        }

        Some(connection)
    }

    /// Closes the connection to `id` and sends `goodbye` to the peer.
    pub(crate) fn close(&mut self, id: TId, goodbye: IpPacket, now: Timestamp) -> Result<()> {
        let connection = self
            .established
            .remove(&id)
            .context("Cannot close unknown connection")?;

        tracing::debug!("Connection closed proactively (goodbye pending)");

        let goodbye = Goodbye {
            packet: goodbye,
            deadline: now + GOODBYE_TIMEOUT,
        };
        self.closing.insert(id, (connection, goodbye));

        Ok(())
    }

    pub(crate) fn remove_closing(
        &mut self,
        filter: impl Fn(&Connection<RId>) -> bool,
        now: Timestamp,
    ) {
        let ids = self
            .closing
            .iter()
            .filter_map(|(id, (c, _))| filter(c).then_some(*id))
            .collect::<Vec<_>>();

        for id in ids {
            self.remove_established(&id, now);
        }
    }

    pub(crate) fn handle_timeout(
        &mut self,
        allocations: &mut Allocations<RId>,
        transmits: &mut VecDeque<Transmit>,
        events: &mut VecDeque<Event<TId, RId>>,
        inflight_stun_requests: &mut InflightStunRequests<TId>,
        now: Timestamp,
    ) {
        self.reindex();

        // Only look for connections without a relay if one was indexed, so we don't check all connections on every timeout.
        if mem::take(&mut self.missing_relay) {
            for (cid, connection) in self.established.filter_mut(|c| c.relay.is_none()) {
                connection.assign_relay(cid, allocations, events, now);

                // Without a relay to sample, the remaining connections cannot get one either.
                if connection.relay.is_none() {
                    self.missing_relay = true;
                    break;
                }
            }

            self.reindex();
        }

        for (cid, connection) in self.established.due_mut(now) {
            connection.handle_timeout(
                cid,
                now,
                allocations,
                transmits,
                events,
                inflight_stun_requests,
                &mut self.validated_paths,
            );
        }

        for remote in self.validated_paths.drain_contested() {
            tracing::debug!(%remote, "Remote address contested by several connections");
            self.contested_addresses.add(1, &[]);

            for (cid, c) in self.established.iter_mut() {
                c.remove_contested_candidates(cid, remote, now);
            }
        }

        for (&cid, (connection, goodbye)) in self.closing.iter_mut() {
            if now >= goodbye.deadline {
                tracing::debug!(id = %cid, state = %connection.state, index = %connection.tunnel.id(), "Connection closed proactively (failed to send goodbye in time)");
                connection.state = ConnectionState::Failed;
                continue;
            }

            connection.handle_timeout(
                cid,
                now,
                allocations,
                transmits,
                &mut VecDeque::new(),
                inflight_stun_requests,
                &mut ValidatedPaths::default(),
            );

            // The goodbye may have to wait for a channel binding or a handshake, e.g. when
            // the peer's handshake response arrived but it has not confirmed the session yet.
            let Ok(socket) = connection.ready_socket(cid) else {
                continue;
            };

            let encrypted = connection
                .encapsulate(cid, socket, &goodbye.packet, now, allocations)
                .and_then(|batch| {
                    let Some(batch) = batch else {
                        return Ok(None);
                    };

                    let transmit = batch.encrypt_single(&goodbye.packet)?;

                    Ok(Some(transmit))
                });

            let transmit = match encrypted {
                Ok(Some(transmit)) => transmit,
                Ok(None) => {
                    tracing::debug!(%cid, "Cannot send goodbye yet");
                    continue;
                }
                Err(e) => {
                    tracing::debug!(%cid, "Cannot send goodbye yet: {e:#}");
                    continue;
                }
            };

            transmits.push_back(transmit);
            tracing::info!(%cid, "Connection closed proactively (sent goodbye)");
            connection.state = ConnectionState::Failed;
        }

        self.reindex();
        self.remove_failed(events, now);
    }

    /// Soft-resets all connections for a roam.
    ///
    /// The roam restarts all allocations, so every connection waits for a relay again.
    pub(crate) fn reset_for_roam(&mut self, now: Timestamp) -> usize {
        let mut num_connections = 0;

        for (cid, conn) in self.iter_mut() {
            conn.reset_for_roam(now);
            conn.clear_relay(cid);

            num_connections += 1;
        }

        num_connections
    }

    pub(crate) fn clear_relays(&mut self, removed_allocations: impl Iterator<Item = RId>) {
        for removed_relay in removed_allocations {
            for (cid, c) in self.iter_mut_by_relay(removed_relay) {
                c.clear_relay(cid);
            }
        }
    }

    pub(crate) fn insert_established(
        &mut self,
        id: TId,
        connection: Connection<RId>,
    ) -> Option<Connection<RId>> {
        let tunnel_id = connection.tunnel.id();
        let local_ufrag = connection.agent.local_ufrag().map(|s| s.to_owned());
        let existing = self.established.insert(id, connection);

        // Remove previous mappings for connection.
        self.established_by_tunnel_id.retain(|_, c| c != &id);
        self.established_by_tunnel_id.insert(tunnel_id, id);
        if let Some(ufrag) = local_ufrag {
            self.established_by_local_ufrag.insert(ufrag, id);
        }
        if existing.is_some() {
            self.validated_paths.remove(&id);
        }

        existing
    }

    pub(crate) fn iter_mut_by_relay(
        &mut self,
        id: RId,
    ) -> impl Iterator<Item = (TId, &mut Connection<RId>)> + '_ {
        self.established.filter_mut(move |c| c.relay == Some(id))
    }

    pub(crate) fn iter_mut(&mut self) -> impl Iterator<Item = (TId, &mut Connection<RId>)> {
        self.established.iter_mut()
    }

    pub(crate) fn get_mut(&mut self, id: &TId, now: Timestamp) -> Result<&mut Connection<RId>> {
        let connection = self
            .established
            .get_mut(id)
            .with_context(|| UnknownConnection::by_id(*id, &self.disconnected_ids, now))?;

        Ok(connection)
    }

    pub(crate) fn get_established(&self, id: &TId) -> Option<&Connection<RId>> {
        self.established.get(id)
    }

    pub(crate) fn get_established_mut_by_tunnel_id(
        &mut self,
        tunnel_id: sanstun::TunnelId,
        now: Timestamp,
    ) -> Result<(TId, &mut Connection<RId>)> {
        let id = *self
            .established_by_tunnel_id
            .get(&tunnel_id)
            .with_context(|| {
                UnknownConnection::by_tunnel_id(tunnel_id, &self.disconnected_tunnel_ids, now)
            })?;

        let connection = self.get_mut_including_closing(&id, now)?;

        Ok((id, connection))
    }

    pub(crate) fn get_established_mut_by_public_key(
        &mut self,
        key: [u8; 32],
        now: Timestamp,
    ) -> Result<(TId, &mut Connection<RId>)> {
        let has_key = |c: &Connection<RId>| c.tunnel.remote_static_public().as_bytes() == &key;

        let (id, conn) = self
            .established
            .filter_mut(has_key)
            .chain(
                self.closing
                    .iter_mut()
                    .map(|(id, (c, _))| (*id, c))
                    .filter(|(_, c)| has_key(c)),
            )
            .next()
            .with_context(|| {
                UnknownConnection::by_public_key(key, &self.disconnected_public_keys, now)
            })?;

        Ok((id, conn))
    }

    pub(crate) fn get_established_mut_for_stun_message(
        &mut self,
        message: &StunMessage,
        inflight_stun_requests: &mut InflightStunRequests<TId>,
        now: Timestamp,
    ) -> Result<(TId, &mut Connection<RId>)> {
        if message.is_binding_request() {
            let (ufrag, _) = message
                .split_username()
                .context("Binding request does not have a USERNAME attribute")?;
            let id = self
                .established_by_local_ufrag
                .get(ufrag)
                .ok_or(UnknownConnection::by_local_ufrag(
                    ufrag,
                    &self.disconnected_ufrags,
                    now,
                ))
                .copied()?;
            let conn = self.get_mut_including_closing(&id, now)?;

            return Ok((id, conn));
        }

        if message.is_successful_binding_response() {
            let trans_id = message.trans_id();
            let id = inflight_stun_requests
                .remove(trans_id)
                .ok_or(UnknownConnection::by_trans_id(trans_id))?;
            let conn = self.get_mut_including_closing(&id, now)?;

            return Ok((id, conn));
        }

        bail!("STUN message is not a BINDING")
    }

    fn get_mut_including_closing(
        &mut self,
        id: &TId,
        now: Timestamp,
    ) -> Result<&mut Connection<RId>> {
        if let Some(connection) = self.established.get_mut(id) {
            return Ok(connection);
        }

        let (connection, _) = self
            .closing
            .get_mut(id)
            .with_context(|| UnknownConnection::by_id(*id, &self.disconnected_ids, now))?;

        Ok(connection)
    }

    pub(crate) fn is_closing(&self, id: &TId) -> bool {
        self.closing.contains_key(id)
    }

    pub(crate) fn iter_established(&self) -> impl Iterator<Item = (TId, &Connection<RId>)> {
        self.established.iter()
    }

    pub(crate) fn len(&self) -> usize {
        self.established.len()
    }

    pub(crate) fn is_connected(&self, id: &TId) -> bool {
        self.established
            .get(id)
            .is_some_and(Connection::is_connected)
    }

    pub(crate) fn clear(&mut self) {
        self.established.clear();
        self.missing_relay = false;
        self.failed.clear();
        self.established_by_tunnel_id.clear();
        self.validated_paths.clear();
    }

    pub(crate) fn iter_ids(&self) -> impl Iterator<Item = TId> + '_ {
        self.established.keys()
    }

    pub(crate) fn all_frostlink(&self) -> bool {
        !self.established.is_empty() && self.established.values().all(|c| c.agent.is_frostlink())
    }

    pub(crate) fn poll_timeout(&mut self) -> Option<Timestamp> {
        self.reindex();

        iter::empty()
            .chain(self.established.poll_timeout())
            .chain(self.closing.values_mut().flat_map(|(c, goodbye)| {
                iter::empty()
                    .chain(Some(goodbye.deadline))
                    .chain(c.poll_timeout())
            }))
            .chain(
                self.disconnected_ids
                    .values()
                    .map(|t| *t + Self::RECENT_DISCONNECT_TIMEOUT)
                    .min(),
            )
            .chain(
                self.disconnected_public_keys
                    .values()
                    .map(|t| *t + Self::RECENT_DISCONNECT_TIMEOUT)
                    .min(),
            )
            .chain(
                self.disconnected_tunnel_ids
                    .values()
                    .map(|t| *t + Self::RECENT_DISCONNECT_TIMEOUT)
                    .min(),
            )
            .min()
    }

    /// Re-indexes the connections touched since the last call.
    fn reindex(&mut self) {
        let missing_relay = &mut self.missing_relay;
        let failed = &mut self.failed;

        self.established.reindex(|id, connection| {
            *missing_relay |= connection.relay.is_none();

            if connection.is_failed() {
                failed.push(id);
            }
        });
    }

    fn remove_failed(&mut self, events: &mut VecDeque<Event<TId, RId>>, now: Timestamp) {
        self.remove_closing(Connection::is_failed, now);

        for id in mem::take(&mut self.failed) {
            if !self.established.get(&id).is_some_and(Connection::is_failed) {
                continue;
            }
            let Some(conn) = self.established.remove(&id) else {
                continue;
            };

            events.push_back(Event::ConnectionFailed(id));

            for (tunnel_id, _) in self.established_by_tunnel_id.extract_if(|_, c| *c == id) {
                self.disconnected_tunnel_ids.insert(tunnel_id, now);
            }
            self.disconnected_public_keys
                .insert(conn.tunnel.remote_static_public().to_bytes(), now);
            self.disconnected_ids.insert(id, now);
            if let Some(ufrag) = conn.agent.local_ufrag() {
                self.established_by_local_ufrag.remove(ufrag);
                self.disconnected_ufrags.insert(ufrag.to_owned(), now);
            }
            self.validated_paths.remove(&id);
        }

        self.disconnected_ids
            .retain(|_, v| now.duration_since(*v) < Self::RECENT_DISCONNECT_TIMEOUT);
        self.disconnected_public_keys
            .retain(|_, v| now.duration_since(*v) < Self::RECENT_DISCONNECT_TIMEOUT);
        self.disconnected_tunnel_ids
            .retain(|_, v| now.duration_since(*v) < Self::RECENT_DISCONNECT_TIMEOUT);
        self.disconnected_ufrags
            .retain(|_, v| now.duration_since(*v) < Self::RECENT_DISCONNECT_TIMEOUT);
    }
}

impl<RId> PollTimeout for Connection<RId> {
    fn poll_timeout(&mut self) -> Option<Timestamp> {
        Connection::poll_timeout(self)
    }
}

#[derive(Debug)]
struct Goodbye {
    packet: IpPacket,
    deadline: Timestamp,
}

#[derive(Debug)]
pub struct UnknownConnection {
    kind: &'static str,
    id: String,
    disconnected_for: Option<SignedDuration>,
}

impl UnknownConnection {
    fn by_id<TId>(
        id: TId,
        disconnected_ids: &HashMap<TId, Timestamp, FastRandomState>,
        now: Timestamp,
    ) -> Self
    where
        TId: fmt::Display + Eq + Hash,
    {
        Self {
            id: id.to_string(),
            kind: "id",
            disconnected_for: disconnected_ids
                .get(&id)
                .map(|disconnected| now.duration_since(*disconnected)),
        }
    }

    fn by_tunnel_id(
        id: sanstun::TunnelId,
        disconnected_tunnel_ids: &HashMap<sanstun::TunnelId, Timestamp, FastRandomState>,
        now: Timestamp,
    ) -> Self {
        Self {
            id: id.to_string(),
            kind: "tunnel id",
            disconnected_for: disconnected_tunnel_ids
                .get(&id)
                .map(|disconnected| now.duration_since(*disconnected)),
        }
    }

    fn by_public_key(
        key: [u8; 32],
        disconnected_public_keys: &HashMap<[u8; 32], Timestamp, FastRandomState>,
        now: Timestamp,
    ) -> Self {
        Self {
            id: into_u256(key).to_string(),
            kind: "public key",
            disconnected_for: disconnected_public_keys
                .get(&key)
                .map(|disconnected| now.duration_since(*disconnected)),
        }
    }

    fn by_local_ufrag(
        key: &str,
        disconnected_ufrags: &HashMap<String, Timestamp, FastRandomState>,
        now: Timestamp,
    ) -> Self {
        Self {
            id: key.to_owned(),
            kind: "ufrag",
            disconnected_for: disconnected_ufrags
                .get(key)
                .map(|disconnected| now.duration_since(*disconnected)),
        }
    }

    fn by_trans_id(key: TransId) -> Self {
        Self {
            id: format!("{key:?}"),
            kind: "STUN trans ID",
            disconnected_for: None,
        }
    }

    pub fn recently_disconnected(&self) -> bool {
        self.disconnected_for.is_some()
    }

    /// The error message without the ID, which may be chosen by an unauthenticated peer.
    pub fn metric_label(&self) -> &'static str {
        match (self.kind, self.recently_disconnected()) {
            ("id", false) => "No connection for id",
            ("id", true) => "No connection for id (recently disconnected)",
            ("tunnel id", false) => "No connection for tunnel id",
            ("tunnel id", true) => "No connection for tunnel id (recently disconnected)",
            ("public key", false) => "No connection for public key",
            ("public key", true) => "No connection for public key (recently disconnected)",
            ("ufrag", false) => "No connection for ufrag",
            ("ufrag", true) => "No connection for ufrag (recently disconnected)",
            ("STUN trans ID", _) => "No connection for STUN trans ID",
            (_, _) => "No connection",
        }
    }
}

impl std::error::Error for UnknownConnection {}

impl fmt::Display for UnknownConnection {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "No connection for {} {}", self.kind, self.id)?;

        if let Some(disconnected_for) = self.disconnected_for {
            write!(f, " (disconnected for {disconnected_for:?})")?;
        }

        Ok(())
    }
}

fn into_u256(key: [u8; 32]) -> bnum::Uint<32> {
    bnum::types::U256::from_str_radix(&hex::encode(key), 16)
        .expect("array of 32 u8's fits into u256")
}

#[cfg(test)]
mod tests {
    use is::IceAgent;
    use rand::random;
    use ringbuffer::AllocRingBuffer;
    use zeroize::Zeroizing;

    use std::net::{Ipv4Addr, SocketAddrV4};

    use crate::{
        IceConfig, RelaySocket,
        node::{ConnectionState, allocations::Allocations},
    };
    use stun_codec::rfc5389::attributes::{Realm, Username};

    use super::*;

    #[test]
    fn explicitly_removed_connection() {
        let mut connections = Connections::default();
        let mut now = Timestamp::UNIX_EPOCH;

        let (id, idx, key) = insert_dummy_connection(&mut connections);

        connections.remove_established(&id, now);
        handle_timeout(&mut connections, now);

        now += Duration::from_secs(1);

        assert_disconnected(&mut connections, id, idx, key, now, true);

        now += Duration::from_secs(5);
        handle_timeout(&mut connections, now);

        assert_disconnected(&mut connections, id, idx, key, now, false);
    }

    #[test]
    fn failed_connection() {
        let mut connections = Connections::default();
        let mut now = Timestamp::UNIX_EPOCH;

        let (id, idx, key) = insert_dummy_connection(&mut connections);

        connections.get_mut(&id, now).unwrap().state = ConnectionState::Failed;
        handle_timeout(&mut connections, now);
        now += Duration::from_secs(1);

        assert_disconnected(&mut connections, id, idx, key, now, true);

        now += Duration::from_secs(5);
        handle_timeout(&mut connections, now);

        assert_disconnected(&mut connections, id, idx, key, now, false);
    }

    #[test]
    fn can_make_u256_out_of_byte_array() {
        let bytes = random();
        let _num = into_u256(bytes);
    }

    #[test]
    fn u256_renders_as_int() {
        let num = into_u256([1; 32]);

        assert_eq!(
            num.to_string(),
            "454086624460063511464984254936031011189294057512315937409637584344757371137"
        );
    }

    #[test]
    fn connection_without_relay_gets_one_once_available() {
        let mut connections: Connections<u32, u32> = Connections::default();
        let mut allocations: Allocations<u32> = Allocations::for_test();

        let conn = new_connection(Some(1), [1u8; 32]);
        connections.insert_established(1, conn);

        connections.clear_relays(std::iter::once(1u32));

        assert_eq!(
            connections
                .get_mut(&1, Timestamp::UNIX_EPOCH)
                .unwrap()
                .relay,
            None
        );

        add_sampleable_allocation(&mut allocations, 2, Timestamp::UNIX_EPOCH);
        handle_timeout_with_allocations(&mut connections, &mut allocations, Timestamp::UNIX_EPOCH);

        assert_eq!(
            connections
                .get_mut(&1, Timestamp::UNIX_EPOCH)
                .unwrap()
                .relay,
            Some(2)
        );
    }

    #[test]
    fn roam_reset_makes_connections_wait_for_a_relay() {
        // The portal may hand out relays under new IDs after a roam; connections
        // must not stay pinned to relays that no longer exist.
        let mut connections: Connections<u32, u32> = Connections::default();
        let mut allocations: Allocations<u32> = Allocations::for_test();

        let mut conn = new_connection(Some(1), [1u8; 32]);
        conn.agent = crate::agent::Agent::frostlink();
        connections.insert_established(1, conn);

        connections.reset_for_roam(Timestamp::UNIX_EPOCH);

        assert_eq!(
            connections
                .get_mut(&1, Timestamp::UNIX_EPOCH)
                .unwrap()
                .relay,
            None
        );

        add_sampleable_allocation(&mut allocations, 2, Timestamp::UNIX_EPOCH);
        handle_timeout_with_allocations(&mut connections, &mut allocations, Timestamp::UNIX_EPOCH);

        assert_eq!(
            connections
                .get_mut(&1, Timestamp::UNIX_EPOCH)
                .unwrap()
                .relay,
            Some(2)
        );
    }

    fn add_sampleable_allocation(allocations: &mut Allocations<u32>, rid: u32, now: Timestamp) {
        allocations.upsert(
            rid,
            RelaySocket::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 3478 + rid as u16)),
            Username::new("user".to_owned()).unwrap(),
            "pass".to_owned(),
            Realm::new("firezone".to_owned()).unwrap(),
            now,
        );
        // Simulate a successful response so the relay is eligible for sampling.
        allocations.receive_binding_response(&rid, Duration::from_millis(20), now);
    }

    fn handle_timeout(connections: &mut Connections<u32, u32>, now: Timestamp) {
        handle_timeout_with_allocations(connections, &mut Allocations::for_test(), now);
    }

    fn handle_timeout_with_allocations(
        connections: &mut Connections<u32, u32>,
        allocations: &mut Allocations<u32>,
        now: Timestamp,
    ) {
        connections.handle_timeout(
            allocations,
            &mut VecDeque::new(),
            &mut VecDeque::default(),
            &mut InflightStunRequests::default(),
            now,
        );
    }

    fn insert_dummy_connection(
        connections: &mut Connections<u32, u32>,
    ) -> (u32, sanstun::TunnelId, sanstun::PublicKey) {
        let conn = new_connection(Some(0), [1u8; 32]);
        let id = 1;
        let idx = conn.tunnel.id();
        let key = conn.tunnel.remote_static_public();
        connections.insert_established(id, conn);

        (id, idx, key)
    }

    #[expect(clippy::disallowed_methods, reason = "This is a test.")]
    fn assert_disconnected(
        connections: &mut Connections<u32, u32>,
        id: u32,
        idx: sanstun::TunnelId,
        key: sanstun::PublicKey,
        now: Timestamp,
        is_recently_disconnected: bool,
    ) {
        // Get by ID
        let err = connections
            .get_mut(&id, now)
            .unwrap_err()
            .downcast::<UnknownConnection>()
            .unwrap();

        assert_eq!(err.recently_disconnected(), is_recently_disconnected);

        // Get by index
        let err = connections
            .get_established_mut_by_tunnel_id(idx, now)
            .unwrap_err()
            .downcast::<UnknownConnection>()
            .unwrap();

        assert_eq!(err.recently_disconnected(), is_recently_disconnected);

        // Get by key
        let err = connections
            .get_established_mut_by_public_key(key.to_bytes(), now)
            .unwrap_err()
            .downcast::<UnknownConnection>()
            .unwrap();

        assert_eq!(err.recently_disconnected(), is_recently_disconnected);
    }

    fn new_connection(relay: Option<u32>, key: [u8; 32]) -> Connection<u32> {
        let anchor = crate::test_anchor();
        let tunnel =
            sanstun::Interface::new(Zeroizing::new(random()), anchor.instant, Duration::ZERO)
                .new_tunnel(
                    sanstun::PublicKey::from(key),
                    sanstun::TunnelConfig::default(),
                    anchor.instant,
                )
                .unwrap();

        Connection {
            agent: crate::agent::Agent::ice(IceAgent::new(is::IceCreds::new()), anchor),
            tunnel,
            anchor,
            preshared_key: sanstun::StaticSecret::from(Zeroizing::new([0; 32])),
            remote_pub_key: sanstun::PublicKey::from(rand::random::<[u8; 32]>()),
            last_proactive_handshake_sent_at: None,
            relay,
            state: crate::node::ConnectionState::Connecting {
                wg_buffer: AllocRingBuffer::new(1),
            },
            disconnected_at: None,
            intent_sent_at: Timestamp::UNIX_EPOCH,
            candidate_timeout: None,
            first_handshake_completed_at: None,
            default_ice_config: IceConfig::client_default(),
            idle_ice_config: IceConfig::client_idle(),
            poll_timeout_cache: Default::default(),
        }
    }
}
