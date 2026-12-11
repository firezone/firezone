//! Connlib tunnel implementation.
//!
//! This is both the wireguard and ICE implementation that should work in tandem.
//! [Tunnel] is the main entry-point for this crate.
//!
//! The sans-IO core (the [`ClientState`] / [`GatewayState`] state machines and all
//! supporting, side-effect-free logic) lives in the [`tunnel_proto`] crate and is
//! re-exported from here so that downstream consumers see a single, unchanged API.

#![cfg_attr(test, allow(clippy::unwrap_used))]
#![cfg_attr(test, allow(clippy::print_stdout))]
#![cfg_attr(test, allow(clippy::print_stderr))]

use anyhow::{Context as _, ErrorExt as _, Result};
use connlib_model::PublicKey;
use eventloop_budget::Budget;
use futures::{FutureExt, future::BoxFuture};
use io::{CryptoWorkers, Io};
use jiff::Timestamp;
use otel_instruments::{Direction, DroppedPackets, Interface, TunPacketCounts, UdpPacketCounts};
use packet_counts::ip_version;
use prefetch::IteratorExt as _;
use socket_factory::{SocketFactory, TcpSocket, UdpSocket};
use sockets::Sockets;
use std::{
    collections::BTreeSet,
    future, mem,
    net::{IpAddr, SocketAddr},
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};
use tun::Tun;

mod io;
mod packet_counts;
mod resolver;
mod sockets;
mod utils;

pub use tunnel_proto::*;

pub use io::TunChannelClosed;
pub use resolver::DnsResolverThreadStopped;
pub use resolver::{ResolverControl, ResolverQuery, ResolverTaskEnds};
pub use snownet::UnknownConnection;
pub use sockets::{DEFAULT_LISTEN_PORT, SocketThreadEnds, UdpSocketThreadStopped};
pub use utils::turn;

/// How many times we will at most loop before force-yielding from [`Tunnel::poll_next_event`].
///
/// It is obviously system-dependent, how long it takes for the event loop to exhaust these iterations.
/// It has been measured that on GitHub's standard Linux runners, 3000 iterations is roughly 1s during an iperf run.
/// With 5000, we could not reproduce the force-yielding to be needed.
/// Thus, it is chosen as a safe, upper boundary that is not meant to be hit (and thus doesn't affect performance), yet acts as a safe guard, just in case.
const MAX_EVENTLOOP_ITERS: u32 = 5000;

pub type GatewayTunnel = Tunnel<GatewayState>;
pub type ClientTunnel = Tunnel<ClientState>;

/// A collection of errors that occurred during a single event-loop tick.
///
/// This type purposely doesn't provide a `From` implementation for any errors.
/// We want compile-time safety inside the event-loop that we don't abort processing in the middle of a packet batch.
#[derive(Debug, Default)]
pub struct TunnelError {
    errors: Vec<anyhow::Error>,
}

impl TunnelError {
    pub fn single(e: impl Into<anyhow::Error>) -> Self {
        Self {
            errors: vec![e.into()],
        }
    }

    pub fn push(&mut self, e: impl Into<anyhow::Error>) {
        self.errors.push(e.into());
    }

    pub fn is_empty(&self) -> bool {
        self.errors.is_empty()
    }

    pub fn drain(&mut self) -> impl Iterator<Item = anyhow::Error> {
        mem::take(&mut self.errors).into_iter()
    }
}

impl Drop for TunnelError {
    fn drop(&mut self) {
        debug_assert!(
            self.errors.is_empty(),
            "should never drop `TunnelError` without consuming errors"
        );

        if !self.errors.is_empty() {
            tracing::error!("should never drop `TunnelError` without consuming errors")
        }
    }
}

/// [`Tunnel`] glues together connlib's [`Io`] component and the respective (pure) state of a client or gateway.
///
/// Most of connlib's functionality is implemented as a pure state machine in [`ClientState`] and [`GatewayState`].
/// The only job of [`Tunnel`] is to take input from the TUN [`Device`](crate::io::Device), [`Sockets`] or time and pass it to the respective state.
pub struct Tunnel<TRoleState> {
    /// (pure) state that differs per role, either [`ClientState`] or [`GatewayState`].
    role_state: TRoleState,

    /// The I/O component of connlib.
    ///
    /// Handles all side-effects.
    io: Io,

    packet_counter: opentelemetry::metrics::Counter<u64>,
    socket_rebinds: opentelemetry::metrics::Counter<u64>,
    dropped_packets: DroppedPackets,

    /// The local IPs advertised as host candidates on our UDP port.
    additional_host_candidates: Vec<IpAddr>,

    /// Set when the last poll handled IO whose effects only `handle_timeout` completes.
    ///
    /// Not every component advertises a deadline for that work, so the tunnel says so itself:
    /// [`Tunnel::next_timeout`] reports `now` and the alarm rings straight away.
    needs_timeout: bool,
}

impl<TRoleState> Tunnel<TRoleState> {
    /// Creates a tunnel around `role_state` that does all its work on the calling thread: the
    /// crypto jobs as they are submitted, the TUN device's, the IPv4 and IPv6 sockets' and the
    /// recursive DNS resolver's through the returned [`FakeTunnelEnds`].
    ///
    /// The sockets listen on `listen_port`. Nothing else can bind a socket.
    pub fn fake(role_state: TRoleState, listen_port: u16) -> (Self, FakeTunnelEnds) {
        let (sockets, socket_v4, socket_v6) = Sockets::fake(listen_port);
        let (tun, tun_inbound, tun_outbound) = tun::fake(tun::CHANNEL_CAPACITY);
        let (resolver, dns) = resolver::channels();
        let tcp: Arc<dyn SocketFactory<TcpSocket>> =
            Arc::new(|_| Err(std::io::ErrorKind::Unsupported.into()));
        let udp: Arc<dyn SocketFactory<UdpSocket>> =
            Arc::new(|_| Err(std::io::ErrorKind::Unsupported.into()));
        let mut tunnel = Self {
            role_state,
            io: Io::new(
                sockets,
                CryptoWorkers::with_num_workers(0),
                resolver,
                tcp,
                udp,
            ),
            packet_counter: otel_instruments::network_packet_count(),
            socket_rebinds: otel_instruments::socket_rebinds(),
            dropped_packets: DroppedPackets::new(),
            additional_host_candidates: Vec::new(),
            needs_timeout: false,
        };

        tunnel.set_tun(tun);

        let ends = FakeTunnelEnds {
            socket_v4,
            socket_v6,
            dns,
            tun_inbound,
            tun_outbound,
        };

        (tunnel, ends)
    }

    pub fn state(&self) -> &TRoleState {
        &self.role_state
    }

    pub fn state_mut(&mut self) -> &mut TRoleState {
        &mut self.role_state
    }

    pub fn into_state(self) -> TRoleState {
        self.role_state
    }

    pub fn set_tun(&mut self, tun: Box<dyn Tun>) {
        self.io.set_tun(tun);
    }

    pub fn rebind_dns(&mut self, sockets: Vec<SocketAddr>) -> Result<(), TunnelError> {
        self.io.rebind_dns(sockets)?;

        Ok(())
    }
}

/// The per-role behaviour of a [`Tunnel`], implemented by [`ClientState`] and [`GatewayState`].
pub trait Role: Sized {
    type Event;

    fn poll_next_event(
        tunnel: &mut Tunnel<Self>,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<Self::Event, TunnelError>>;
    fn poll_timeout(&mut self) -> Option<Timestamp>;
    fn handle_timeout(&mut self, now: Timestamp);
    fn reset(&mut self, now: Timestamp, reason: ResetReason);
    fn set_additional_host_candidates(&mut self, sockets: Vec<SocketAddr>, now: Timestamp);
}

impl Role for ClientState {
    type Event = ClientEvent;

    fn poll_next_event(
        tunnel: &mut Tunnel<Self>,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<Self::Event, TunnelError>> {
        tunnel.poll_client_event(cx, now)
    }

    fn poll_timeout(&mut self) -> Option<Timestamp> {
        ClientState::poll_timeout(self)
    }

    fn handle_timeout(&mut self, now: Timestamp) {
        ClientState::handle_timeout(self, now);
    }

    fn reset(&mut self, now: Timestamp, reason: ResetReason) {
        ClientState::reset(self, now, reason);
    }

    fn set_additional_host_candidates(&mut self, sockets: Vec<SocketAddr>, now: Timestamp) {
        ClientState::set_additional_host_candidates(self, sockets, now);
    }
}

impl Role for GatewayState {
    type Event = GatewayEvent;

    fn poll_next_event(
        tunnel: &mut Tunnel<Self>,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<Self::Event, TunnelError>> {
        tunnel.poll_gateway_event(cx, now)
    }

    fn poll_timeout(&mut self) -> Option<Timestamp> {
        GatewayState::poll_timeout(self)
    }

    fn handle_timeout(&mut self, now: Timestamp) {
        GatewayState::handle_timeout(self, now);
    }

    fn reset(&mut self, now: Timestamp, reason: ResetReason) {
        GatewayState::reset(self, now, reason);
    }

    fn set_additional_host_candidates(&mut self, sockets: Vec<SocketAddr>, now: Timestamp) {
        GatewayState::set_additional_host_candidates(self, sockets, now);
    }
}

impl<R: Role> Tunnel<R> {
    pub fn poll_next_event(
        &mut self,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<R::Event, TunnelError>> {
        R::poll_next_event(self, cx, now)
    }

    /// The instant by which the event loop must poll again.
    ///
    /// Asks the state once, so call this right before suspending rather than on every wake-up.
    pub fn next_timeout(&mut self, now: Timestamp) -> Option<Timestamp> {
        if mem::take(&mut self.needs_timeout) {
            return Some(now);
        }

        self.role_state.poll_timeout()
    }

    pub fn handle_timeout(&mut self, now: Timestamp) {
        self.role_state.handle_timeout(now);
    }

    /// The local port our UDP sockets are bound to.
    pub fn listen_port(&self) -> u16 {
        self.io.listen_port()
    }

    /// Advertises the given local IPs as additional host candidates on our UDP port.
    pub fn set_additional_host_candidates(&mut self, ips: Vec<IpAddr>, now: Timestamp) {
        self.role_state.set_additional_host_candidates(
            listen_sockets(ips.clone(), self.io.listen_port()),
            now,
        );
        self.additional_host_candidates = ips;
    }

    /// Binds our UDP sockets to a new port that the OS picks and resets.
    pub fn reset_on_new_port(&mut self, now: Timestamp) {
        self.socket_rebinds.add(1, &[]);
        self.io.reset_on_new_port();
        let ips = mem::take(&mut self.additional_host_candidates);
        self.set_additional_host_candidates(ips, now);
        self.handle_overdue_timeout(now);
        self.reset_role_state(ResetReason::SocketTaken, now);
    }

    fn reset_role_state(&mut self, reason: ResetReason, now: Timestamp) {
        otel_instruments::network_resets().add(
            1,
            &[opentelemetry::KeyValue::new(
                "connlib.network.reset.reason",
                reason,
            )],
        );
        self.role_state.reset(now, reason);
    }

    fn handle_overdue_timeout(&mut self, now: Timestamp) {
        if self
            .role_state
            .poll_timeout()
            .is_some_and(|timeout| timeout <= now)
        {
            self.role_state.handle_timeout(now);
        }
    }
}

impl ClientTunnel {
    pub fn new(
        tcp_socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
        udp_socket_factory: Arc<dyn SocketFactory<UdpSocket>>,
        records: BTreeSet<DnsResourceRecord>,
        is_internet_resource_active: bool,
        now: Timestamp,
        anchor: clock::Anchor,
    ) -> Self {
        Self {
            io: Io::new(
                Sockets::new(udp_socket_factory.clone(), DEFAULT_LISTEN_PORT),
                CryptoWorkers::default(),
                resolver::spawn(
                    tcp_socket_factory.clone(),
                    udp_socket_factory.clone(),
                    BTreeSet::default(),
                ),
                tcp_socket_factory,
                udp_socket_factory,
            ),
            role_state: ClientState::new(
                rand::random(),
                records,
                is_internet_resource_active,
                now,
                anchor,
            ),
            packet_counter: otel_instruments::network_packet_count(),
            socket_rebinds: otel_instruments::socket_rebinds(),
            dropped_packets: DroppedPackets::new(),
            additional_host_candidates: Vec::new(),
            needs_timeout: false,
        }
    }

    pub fn public_key(&self) -> PublicKey {
        self.role_state.public_key()
    }

    pub fn reset(&mut self, reason: ResetReason, now: Timestamp) {
        self.handle_overdue_timeout(now);
        self.reset_role_state(reason, now);
        self.io.reset();
    }

    /// Drops every datagram sent directly to a peer while `enabled`, forcing connections through a relay.
    pub fn set_force_relayed_connections(&self, enabled: bool) {
        self.io.set_force_relayed_connections(enabled);
    }

    pub fn update_system_resolvers(&mut self, resolvers: Vec<IpAddr>) -> Vec<IpAddr> {
        let resolvers = self.role_state.update_system_resolvers(resolvers);
        self.io
            .send_resolver_control(ResolverControl::SystemResolvers(resolvers.clone()));

        resolvers
    }

    /// Shut down the Client tunnel.
    pub fn shut_down(mut self, now: Timestamp) -> BoxFuture<'static, Result<()>> {
        // Initiate shutdown.
        self.role_state.shut_down(now);

        // Drain all UDP packets that need to be sent.
        while let Some(trans) = self.role_state.poll_transmit() {
            self.io.send_network(trans);
        }

        // Return a future that "owns" our IO, polling it until all packets have been flushed.
        async move {
            tokio::time::timeout(
                Duration::from_secs(1),
                future::poll_fn(move |cx| self.io.flush(cx)),
            )
            .await
            .context("Failed to flush within 1s")??;

            Ok(())
        }
        .boxed()
    }

    fn poll_client_event(
        &mut self,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<ClientEvent, TunnelError>> {
        let mut budget = Budget::new(cx.waker(), MAX_EVENTLOOP_ITERS, "client-tunnel");

        while let Some(mut tick) = budget.next() {
            let mut udp_received = UdpPacketCounts::receive(&self.packet_counter);
            let mut tun_received = TunPacketCounts::receive(&self.packet_counter);

            // Pass up existing events.
            if let Some(event) = self.role_state.poll_event() {
                if let ClientEvent::TunInterfaceUpdated(config) = &event {
                    self.io.send_resolver_control(ResolverControl::Upstreams(
                        config.dns_by_sentinel.upstream_servers(),
                    ));
                }

                return Poll::Ready(Ok(event));
            }

            // Drain all buffered IP packets.
            while let Some(packet) = self.role_state.poll_packets() {
                self.io.queue_tun(packet);
                tick.want_continue();
            }

            self.io.flush_tun_batch();

            // Drain all buffered transmits.
            while let Some(trans) = self.role_state.poll_transmit() {
                self.io.send_network(trans);
                tick.want_continue();
            }

            // Drain all scheduled DNS queries.
            while let Some(query) = self.role_state.poll_dns_queries() {
                self.io.send_dns_query(ResolverQuery::new(query, now));
                tick.want_continue();
            }

            // Process all IO sources that are ready.
            if let Poll::Ready(io::Input {
                dns_responses,
                dns_queries: _,
                mut device,
                network,
                decrypted,
                mut error,
            }) = self.io.poll(cx)
            {
                for response in dns_responses {
                    self.role_state.handle_dns_response(response, now);
                    self.needs_timeout = true;

                    tick.want_continue();
                }

                if let Some(packets) = device.as_mut().map(|packets| packets.drain()) {
                    let mut jobs = self.io.new_encrypt_jobs();

                    let mut packets = packets
                        .prefetching()
                        .inspect(|p| tun_received.record(ip_version(p), 1))
                        .peekable();

                    while let Some(packet) = packets.next() {
                        let mut tun_batch = match self.role_state.handle_tun_input(packet, now) {
                            Ok(Some(tun_batch)) => tun_batch,
                            Ok(None) => continue,
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Tun,
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e.context("Failed to handle packet from TUN device"));
                                continue;
                            }
                        };

                        while let Some(packet) = packets.next_if(|p| tun_batch.accepts(p)) {
                            tun_batch.push(packet);
                        }

                        let num_packets = tun_batch.num_packets();

                        match tun_batch.finish() {
                            Ok((encapsulation, packets)) => jobs.add(encapsulation, packets),
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Tun,
                                    Direction::Receive,
                                    &e,
                                    num_packets,
                                );
                                error.push(e.context("Failed to handle packet from TUN device"));
                            }
                        }
                    }

                    self.needs_timeout = true;

                    tick.want_continue();
                }

                if let Some(received) = network {
                    let mut jobs = self.io.new_decrypt_jobs(received);
                    let (mut batches, segments) = jobs.split();
                    let mut segments = segments
                        .inspect(|segment| udp_received.record(segment.from(), segment))
                        .peekable();

                    while let Some(segment) = segments.next() {
                        let (local, from) = (segment.local(), segment.from());

                        let mut batch = match self
                            .role_state
                            .handle_network_input(local, from, &segment, now)
                            .map_err(with_decapsulation_drop_reason)
                            .with_context(|| FailedToHandleNetworkPacket { local, from })
                        {
                            Ok(Some(batch)) => batch,
                            Ok(None) => {
                                self.needs_timeout = true;
                                continue;
                            }
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Udp(from),
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e);
                                continue;
                            }
                        };

                        while segments
                            .next_if(|next| next.may_join(&segment) && batch.push(next))
                            .is_some()
                        {}

                        batches.add(batch.finish(), &segment);
                    }

                    tick.want_continue();
                }

                if let Some(mut decrypted) = decrypted {
                    for io::DecryptedBatch {
                        local,
                        from,
                        ecn,
                        packets,
                    } in decrypted.drain()
                    {
                        let batch = match self
                            .role_state
                            .handle_peer_batch(packets, local, from, now)
                        {
                            Ok(batch) => batch,
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Udp(from),
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e.context(FailedToHandleNetworkPacket { local, from }));
                                continue;
                            }
                        };

                        for result in batch {
                            match result {
                                Ok(Some(packet)) => {
                                    let packet = packet.with_ecn_from_transport(ecn);

                                    self.io.queue_tun(packet);
                                }
                                Ok(None) => self.needs_timeout = true,
                                Err(e) => {
                                    self.dropped_packets.record_error(
                                        Interface::Udp(from),
                                        Direction::Receive,
                                        &e,
                                        1,
                                    );
                                    error.push(
                                        e.context(FailedToHandleNetworkPacket { local, from }),
                                    );
                                }
                            };
                        }
                    }

                    self.io.flush_tun_batch();

                    tick.want_continue();
                }

                if !error.is_empty() {
                    return Poll::Ready(Err(error));
                }
            }
        }

        Poll::Pending
    }
}

impl GatewayTunnel {
    pub fn new(
        tcp_socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
        udp_socket_factory: Arc<dyn SocketFactory<UdpSocket>>,
        nameservers: BTreeSet<IpAddr>,
        listen_port: u16,
        now: Timestamp,
        anchor: clock::Anchor,
    ) -> Self {
        Self {
            io: Io::new(
                Sockets::new(udp_socket_factory.clone(), listen_port),
                CryptoWorkers::default(),
                resolver::spawn(
                    tcp_socket_factory.clone(),
                    udp_socket_factory.clone(),
                    nameservers,
                ),
                tcp_socket_factory,
                udp_socket_factory,
            ),
            role_state: GatewayState::new(rand::random(), now, anchor),
            packet_counter: otel_instruments::network_packet_count(),
            socket_rebinds: otel_instruments::socket_rebinds(),
            dropped_packets: DroppedPackets::new(),
            additional_host_candidates: Vec::new(),
            needs_timeout: false,
        }
    }

    pub fn public_key(&self) -> PublicKey {
        self.role_state.public_key()
    }

    /// Shut down the Gateway tunnel.
    pub fn shut_down(mut self, now: Timestamp) -> BoxFuture<'static, Result<()>> {
        // Initiate shutdown.
        self.role_state.shut_down(now);

        // Drain all UDP packets that need to be sent.
        while let Some(trans) = self.role_state.poll_transmit() {
            self.io.send_network(trans);
        }

        // Return a future that "owns" our IO, polling it until all packets have been flushed.
        async move {
            tokio::time::timeout(
                Duration::from_secs(1),
                future::poll_fn(move |cx| self.io.flush(cx)),
            )
            .await
            .context("Failed to flush within 1s")??;

            Ok(())
        }
        .boxed()
    }

    fn poll_gateway_event(
        &mut self,
        cx: &mut Context<'_>,
        now: Timestamp,
    ) -> Poll<Result<GatewayEvent, TunnelError>> {
        let mut budget = Budget::new(cx.waker(), MAX_EVENTLOOP_ITERS, "gateway-tunnel");

        while let Some(mut tick) = budget.next() {
            let mut udp_received = UdpPacketCounts::receive(&self.packet_counter);
            let mut tun_received = TunPacketCounts::receive(&self.packet_counter);

            // Pass up existing events.
            if let Some(other) = self.role_state.poll_event() {
                return Poll::Ready(Ok(other));
            }

            // Drain all buffered transmits.
            while let Some(trans) = self.role_state.poll_transmit() {
                self.io.send_network(trans);

                tick.want_continue();
            }

            // Process all IO sources that are ready.
            if let Poll::Ready(io::Input {
                dns_responses,
                dns_queries,
                mut device,
                network,
                decrypted,
                mut error,
            }) = self.io.poll(cx)
            {
                for response in dns_responses {
                    let message = response.message.unwrap_or_else(|e| {
                        tracing::debug!("DNS query failed: {e}");

                        dns_types::Response::servfail(&response.query)
                    });

                    match response.transport {
                        dns::Transport::Udp => {
                            if let Err(e) = self.io.send_udp_dns_response(
                                response.remote,
                                response.local,
                                message,
                            ) {
                                error.push(e);
                            }
                        }
                        dns::Transport::Tcp => {
                            if let Err(e) = self.io.send_tcp_dns_response(
                                response.remote,
                                response.local,
                                message,
                            ) {
                                error.push(e);
                            }
                        }
                    }

                    tick.want_continue();
                }

                if let Some(packets) = device.as_mut().map(|packets| packets.drain()) {
                    let mut jobs = self.io.new_encrypt_jobs();

                    let mut packets = packets
                        .prefetching()
                        .inspect(|p| tun_received.record(ip_version(p), 1))
                        .peekable();

                    while let Some(packet) = packets.next() {
                        let mut tun_batch = match self.role_state.handle_tun_input(packet, now) {
                            Ok(Some(tun_batch)) => tun_batch,
                            Ok(None) => continue,
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Tun,
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e.context("Failed to handle packet from TUN device"));
                                continue;
                            }
                        };

                        while let Some(packet) = packets.next_if(|p| tun_batch.accepts(p)) {
                            tun_batch.push(packet);
                        }

                        let num_packets = tun_batch.num_packets();

                        match tun_batch.finish() {
                            Ok((encapsulation, packets)) => jobs.add(encapsulation, packets),
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Tun,
                                    Direction::Receive,
                                    &e,
                                    num_packets,
                                );
                                error.push(e.context("Failed to handle packet from TUN device"));
                            }
                        }
                    }

                    self.needs_timeout = true;

                    tick.want_continue();
                }

                if let Some(received) = network {
                    let mut jobs = self.io.new_decrypt_jobs(received);
                    let (mut batches, segments) = jobs.split();
                    let mut segments = segments
                        .inspect(|segment| udp_received.record(segment.from(), segment))
                        .peekable();

                    while let Some(segment) = segments.next() {
                        let (local, from) = (segment.local(), segment.from());

                        let mut batch = match self
                            .role_state
                            .handle_network_input(local, from, &segment, now)
                            .map_err(with_decapsulation_drop_reason)
                            .with_context(|| FailedToHandleNetworkPacket { local, from })
                        {
                            Ok(Some(batch)) => batch,
                            Ok(None) => {
                                self.needs_timeout = true;
                                continue;
                            }
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Udp(from),
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e);
                                continue;
                            }
                        };

                        while segments
                            .next_if(|next| next.may_join(&segment) && batch.push(next))
                            .is_some()
                        {}

                        batches.add(batch.finish(), &segment);
                    }

                    tick.want_continue();
                }

                if let Some(mut decrypted) = decrypted {
                    for io::DecryptedBatch {
                        local,
                        from,
                        ecn,
                        packets,
                    } in decrypted.drain()
                    {
                        let batch = match self
                            .role_state
                            .handle_peer_batch(packets, local, from, now)
                        {
                            Ok(batch) => batch,
                            Err(e) => {
                                self.dropped_packets.record_error(
                                    Interface::Udp(from),
                                    Direction::Receive,
                                    &e,
                                    1,
                                );
                                error.push(e.context(FailedToHandleNetworkPacket { local, from }));
                                continue;
                            }
                        };

                        for result in batch {
                            match result {
                                Ok(Some(packet)) => {
                                    let packet = packet.with_ecn_from_transport(ecn);

                                    self.io.queue_tun(packet);
                                }
                                Ok(None) => self.needs_timeout = true,
                                Err(e) => {
                                    self.dropped_packets.record_error(
                                        Interface::Udp(from),
                                        Direction::Receive,
                                        &e,
                                        1,
                                    );
                                    error.push(
                                        e.context(FailedToHandleNetworkPacket { local, from }),
                                    );
                                }
                            };
                        }
                    }

                    self.io.flush_tun_batch();

                    tick.want_continue();
                }

                for io::DnsQuery {
                    local,
                    remote,
                    message,
                    transport,
                } in dns_queries
                {
                    match self
                        .role_state
                        .handle_site_dns_query(local, remote, message, transport)
                    {
                        Ok(query) => self
                            .io
                            .send_dns_query(ResolverQuery::new_gateway(query, now)),
                        Err(response) => match transport {
                            dns::Transport::Udp => {
                                if let Err(e) =
                                    self.io.send_udp_dns_response(remote, local, response)
                                {
                                    error.push(e);
                                }
                            }
                            dns::Transport::Tcp => {
                                if let Err(e) =
                                    self.io.send_tcp_dns_response(remote, local, response)
                                {
                                    error.push(e);
                                }
                            }
                        },
                    }

                    tick.want_continue();
                }

                if !error.is_empty() {
                    return Poll::Ready(Err(error));
                }
            }
        }

        Poll::Pending
    }
}

/// The far ends of a [`Tunnel::fake`]'s channels.
pub struct FakeTunnelEnds {
    pub socket_v4: SocketThreadEnds,
    pub socket_v6: SocketThreadEnds,
    pub dns: ResolverTaskEnds,
    /// Packets sent here are read from the TUN device.
    pub tun_inbound: tun::InboundTx,
    /// Receives the packets written to the TUN device.
    pub tun_outbound: tun::OutboundRx,
}

#[derive(Debug, thiserror::Error)]
#[error("Failed to handle packet from network (src {from} dst {local})")]
pub struct FailedToHandleNetworkPacket {
    local: SocketAddr,
    from: SocketAddr,
}

fn listen_sockets(ips: Vec<IpAddr>, port: u16) -> Vec<SocketAddr> {
    ips.into_iter()
        .map(|ip| SocketAddr::new(ip, port))
        .collect()
}

fn with_decapsulation_drop_reason(e: anyhow::Error) -> anyhow::Error {
    if e.any_is::<UnknownConnection>() {
        e.context(DropReason::UnknownConnection)
    } else {
        e.context(DropReason::DecapsulationFailed)
    }
}
