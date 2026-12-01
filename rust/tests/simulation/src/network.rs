use crate::buffered_transmits::BufferedTransmits;
use anyhow::{Context as _, Result, bail};
use connlib_model::{ClientId, GatewayId, RelayId};
use ip_network::IpNetwork;
use ip_network_table::IpNetworkTable;
use itertools::Itertools as _;
use jiff::Timestamp;
use snownet::Transmit;
use std::{
    collections::{BTreeMap, BTreeSet},
    hash::{Hash as _, Hasher as _},
    iter,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    ops::RangeBounds,
    time::Duration,
};
use tracing::Span;

use super::real_client::RealClient;
use super::real_gateway::RealGateway;
use super::real_relay::RealRelay;

#[derive(Clone, derive_more::Debug)]
pub(crate) struct Host<T> {
    inner: T,

    pub(crate) ip4: Option<Ipv4Addr>,
    pub(crate) ip6: Option<Ipv6Addr>,
    pub(crate) port: u16,

    // The latency of incoming and outgoing packets.
    latency: Duration,

    link: Option<LinkInterface>,

    state: HostState,

    #[debug(skip)]
    span: Span,

    /// Messages that have "arrived" and are waiting to be dispatched.
    ///
    /// We buffer them here because we need also apply our latency on inbound packets.
    #[debug(skip)]
    inbox: BufferedTransmits,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HostState {
    Online,
    /// Detached from the network, with timers still running.
    Offline,
    /// Detached from the network and paused until wake-up.
    Asleep,
}

/// A host's interface on a dedicated link to one other host, e.g. a cable between two machines.
///
/// Traffic on a link bypasses the NAT devices of both hosts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LinkInterface {
    pub(crate) ip4: Ipv4Addr,
    pub(crate) ip6: Ipv6Addr,
}

impl LinkInterface {
    fn ips(&self) -> [IpAddr; 2] {
        [self.ip4.into(), self.ip6.into()]
    }
}

/// The filtering behaviour of a host's network edge, per [RFC 4787, section 5](https://datatracker.ietf.org/doc/html/rfc4787#section-5).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FilterMode {
    /// Everything is delivered (endpoint-independent filtering).
    Open,
    /// Inbound is delivered only from IPs the host has sent to (address-dependent filtering).
    AddressRestricted,
    /// Inbound is delivered only from sockets the host has sent to (address and port-dependent filtering).
    PortRestricted,
}

impl FilterMode {
    fn accepts<'a>(
        &self,
        mut sent_to: impl Iterator<Item = &'a SocketAddr>,
        src: SocketAddr,
    ) -> bool {
        match self {
            FilterMode::Open => true,
            FilterMode::AddressRestricted => sent_to.any(|d| d.ip() == src.ip()),
            FilterMode::PortRestricted => sent_to.any(|d| *d == src),
        }
    }
}

/// The mapping behaviour of a NAT, per [RFC 4787, section 4](https://datatracker.ietf.org/doc/html/rfc4787#section-4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mapping {
    /// The same internal socket maps to the same public socket, regardless of destination ("cone" NATs).
    EndpointIndependent,
    /// Each (internal socket, destination) pair mints its own public socket ("symmetric" NATs).
    EndpointDependent,
}

/// The idle-expiry behaviour of a NAT, per [RFC 4787, section 4.3](https://datatracker.ietf.org/doc/html/rfc4787#section-4.3).
///
/// A binding and its filter entries are dropped once they idle past `timeout`.
/// Outbound traffic always refreshes both (REQ-6); whether inbound traffic
/// refreshes the binding is a MAY that differs between NATs, so it is sampled.
/// Filter entries are only ever refreshed by outbound traffic: inbound
/// refreshing them would defeat the filter.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Expiry {
    pub(crate) timeout: Duration,
    pub(crate) inbound_refreshes: bool,
}

/// The mapping, filtering and expiry behaviour of the NAT in front of a host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct EdgeConfig {
    pub(crate) mapping: Mapping,
    pub(crate) filter: FilterMode,
    pub(crate) expiry: Expiry,
}

/// Whether two hosts behind the given edges can establish a direct path by hole-punching.
///
/// Over IPv6 there is no translation, only filtering, and punching through
/// filters always succeeds because both sides advertise their real sockets.
/// Over IPv4, punching fails when one side mints an unpredictable source port
/// per destination (endpoint-dependent mapping) and the other side only
/// accepts packets from sockets it has contacted: the advertised reflexive
/// candidate then never matches the source the peer actually sees.
///
/// Two hosts behind the same NAT reach each other through it (hairpinning), so
/// the same holds for them.
pub(crate) fn direct_path_possible(
    a: EdgeConfig,
    b: EdgeConfig,
    shared_ip4: bool,
    shared_ip6: bool,
) -> bool {
    if shared_ip6 {
        return true;
    }
    if !shared_ip4 {
        return false;
    }

    fn symmetric(e: EdgeConfig) -> bool {
        e.mapping == Mapping::EndpointDependent
    }

    fn port_filtered(e: EdgeConfig) -> bool {
        e.filter == FilterMode::PortRestricted
    }

    !(symmetric(a) && port_filtered(b) || symmetric(b) && port_filtered(a))
}

/// A NAT device that any number of hosts sit behind.
///
/// IPv4 is translated to the device's public address; the IPv4 addresses of the
/// hosts behind it are not routable from other hosts. IPv6 is not translated
/// (there is no NAT66 in the wild) but subject to the same stateful filtering
/// per host, like the "simple security" of [RFC 6092](https://datatracker.ietf.org/doc/html/rfc6092).
///
/// A new mapping keeps the port of its internal socket unless the
/// [`PortAssignment`] gives it a fresh port.
#[derive(Debug, Clone)]
pub(crate) struct Nat {
    ip4: Ipv4Addr,
    mapping: Mapping,
    filter: FilterMode,
    expiry: Expiry,
    assignment: PortAssignment,
    next_port: u16,
    bindings: Vec<Binding>,
    /// IPv6 destinations each host has sent to; the state backing [`FilterMode`] for IPv6.
    sent_to6: BTreeMap<(IpAddr, SocketAddr), Timestamp>,
}

/// How a NAT assigns public ports to new mappings.
#[derive(Debug, Clone)]
pub(crate) enum PortAssignment {
    /// A public port belongs to exactly one mapping, per [RFC 4787, REQ-3](https://datatracker.ietf.org/doc/html/rfc4787#section-4.2.1).
    ///
    /// Endpoint-dependent mappings always get a fresh port, which keeps them unpredictable to
    /// peers, see [`direct_path_possible`].
    Compliant,
    /// Mappings of several internal sockets share a public port ("port overloading").
    ///
    /// A new mapping keeps its internal port even if other mappings hold it, unless it draws a
    /// fresh port with [`Nat::FRESH_PORT_PROBABILITY`]. The draw is seeded by the mapping's internal
    /// socket and destination, so a mapping that expires and is re-created keeps or leaves its
    /// internal port again. An inbound packet goes to the mapping that last sent to its sender, or
    /// else to the one that sent last.
    Overloading { seed: u64 },
}

#[derive(Debug, Clone)]
struct Binding {
    port: u16,
    internal: SocketAddr,
    /// The destination of an endpoint-dependent mapping.
    destination: Option<SocketAddr>,
    /// Destinations this binding has sent to and when it last did; the state backing [`FilterMode`].
    sent_to: BTreeMap<SocketAddr, Timestamp>,
    /// When the binding last carried traffic that refreshes it.
    refreshed_at: Timestamp,
}

impl Nat {
    /// Makes two hosts with the same internal port about equally likely to share their public port
    /// towards a destination or not, so that they often share it towards one destination but not
    /// towards another.
    const FRESH_PORT_PROBABILITY: f64 = 0.3;

    pub(crate) fn new(
        ip4: Ipv4Addr,
        mapping: Mapping,
        filter: FilterMode,
        expiry: Expiry,
        assignment: PortAssignment,
    ) -> Self {
        Self {
            ip4,
            mapping,
            filter,
            expiry,
            assignment,
            next_port: 42000,
            bindings: Vec::default(),
            sent_to6: BTreeMap::default(),
        }
    }

    pub(crate) fn ip4(&self) -> Ipv4Addr {
        self.ip4
    }

    fn edge_config(&self) -> EdgeConfig {
        EdgeConfig {
            mapping: self.mapping,
            filter: self.filter,
            expiry: self.expiry,
        }
    }

    fn egress(&mut self, src: SocketAddr, dst: SocketAddr, now: Timestamp) -> SocketAddr {
        if dst.is_ipv6() {
            self.sent_to6.insert((src.ip(), dst), now);

            return src;
        }

        let timeout = self.expiry.timeout;
        for _ in self
            .bindings
            .extract_if(.., |binding| now >= binding.refreshed_at + timeout)
        {}

        let destination = match self.mapping {
            Mapping::EndpointIndependent => None,
            Mapping::EndpointDependent => Some(dst),
        };

        let existing = self
            .bindings
            .iter_mut()
            .find(|binding| binding.internal == src && binding.destination == destination);

        if let Some(binding) = existing {
            binding.refreshed_at = now;
            binding.sent_to.insert(dst, now);

            return SocketAddr::new(self.ip4.into(), binding.port);
        }

        let port = self.assign_port(src, destination);
        self.bindings.push(Binding {
            port,
            internal: src,
            destination,
            sent_to: BTreeMap::from([(dst, now)]),
            refreshed_at: now,
        });

        SocketAddr::new(self.ip4.into(), port)
    }

    fn assign_port(&mut self, internal: SocketAddr, destination: Option<SocketAddr>) -> u16 {
        let preferred = internal.port();
        let keep = match self.assignment {
            PortAssignment::Compliant => {
                self.mapping == Mapping::EndpointIndependent && !self.is_held(preferred)
            }
            PortAssignment::Overloading { seed } => {
                let mut hasher = std::hash::DefaultHasher::new();
                (seed, internal, destination).hash(&mut hasher);

                fastrand::Rng::with_seed(hasher.finish()).f64() >= Self::FRESH_PORT_PROBABILITY
            }
        };

        if keep {
            return preferred;
        }

        loop {
            let port = self.next_port;
            self.next_port += 1;

            if !self.is_held(port) {
                return port;
            }
        }
    }

    fn is_held(&self, port: u16) -> bool {
        self.bindings.iter().any(|binding| binding.port == port)
    }

    fn ingress(&mut self, src: SocketAddr, dst: SocketAddr, now: Timestamp) -> Result<SocketAddr> {
        let timeout = self.expiry.timeout;
        let fresh = move |sent_at: &Timestamp| now < *sent_at + timeout;

        let destination = match dst.ip() {
            IpAddr::V4(ip) => {
                if ip != self.ip4 {
                    bail!("IPv4 address behind NAT is not routable");
                }

                let filter = self.filter;
                let binding = self
                    .bindings
                    .iter_mut()
                    .filter(|binding| binding.port == dst.port() && fresh(&binding.refreshed_at))
                    .filter(|binding| {
                        let sent_to = binding
                            .sent_to
                            .iter()
                            .filter(|(_, sent_at)| fresh(sent_at))
                            .map(|(dst, _)| dst);

                        filter.accepts(sent_to, src)
                    })
                    .max_by_key(|binding| {
                        (
                            binding.sent_to.get(&src).copied(),
                            binding.sent_to.values().max().copied(),
                        )
                    })
                    .context("no NAT binding admits the sender")?;

                if self.expiry.inbound_refreshes {
                    binding.refreshed_at = now;
                }

                binding.internal
            }
            IpAddr::V6(_) => {
                let sent_to = self
                    .sent_to6
                    .iter()
                    .filter(|((host, _), sent_at)| *host == dst.ip() && fresh(sent_at))
                    .map(|((_, dst), _)| dst);

                if !self.filter.accepts(sent_to, src) {
                    bail!("sender not in NAT filter state");
                }

                dst
            }
        };

        Ok(destination)
    }
}

impl<T> Host<T> {
    pub(crate) fn new(inner: T, latency: Duration, port: u16) -> Self {
        Self {
            inner,
            ip4: None,
            ip6: None,
            port,
            span: Span::none(),
            latency,
            link: None,
            state: HostState::Online,
            inbox: BufferedTransmits::default(),
        }
    }

    pub(crate) fn inner(&self) -> &T {
        &self.inner
    }

    /// Mutable access to `T` must go via this function to ensure the corresponding span is active and tracks all state modifications.
    pub(crate) fn exec_mut<R>(&mut self, f: impl FnOnce(&mut T) -> R) -> R
    where
        T: ExecMutScope,
    {
        let _guard = <T as ExecMutScope>::enter(&self.inner);

        self.span.in_scope(|| f(&mut self.inner))
    }

    pub(crate) fn sending_socket_for(&self, dst: impl Into<IpAddr>) -> Option<SocketAddr> {
        let ip = match dst.into() {
            IpAddr::V4(_) => self.ip4?.into(),
            IpAddr::V6(_) => self.ip6?.into(),
        };

        Some(SocketAddr::new(ip, self.port))
    }

    pub(crate) fn connect_link(&mut self, link: LinkInterface) {
        self.link = Some(link);
    }

    pub(crate) fn unplug_link(&mut self) {
        self.link = None;
    }

    pub(crate) fn link_ips(&self) -> Vec<IpAddr> {
        self.link.iter().flat_map(LinkInterface::ips).collect()
    }

    pub(crate) fn update_interface(&mut self, ip4: Option<Ipv4Addr>, ip6: Option<Ipv6Addr>) {
        self.ip4 = ip4;
        self.ip6 = ip6;
        self.set_online();
    }

    pub(crate) fn set_online(&mut self) {
        self.state = HostState::Online;
    }

    /// Detaches this host from the network, e.g. for the dead window of a roam.
    pub(crate) fn set_offline(&mut self) {
        self.state = HostState::Offline;
    }

    #[allow(dead_code, reason = "Used by the relay sleep transition in PR #16736")]
    pub(crate) fn sleep(&mut self) {
        self.state = HostState::Asleep;
    }

    pub(crate) fn is_offline(&self) -> bool {
        self.state != HostState::Online
    }

    pub(crate) fn is_asleep(&self) -> bool {
        self.state == HostState::Asleep
    }

    pub(crate) fn latency(&self) -> Duration {
        self.latency
    }

    pub(crate) fn receive(&mut self, transmit: Transmit, now: Timestamp) {
        self.inbox.push(transmit, self.latency, now);
    }

    pub(crate) fn poll_inbox(&mut self, now: Timestamp) -> Option<Transmit> {
        self.inbox.pop(now)
    }
}

impl<T> Host<T>
where
    T: PollTimeout,
{
    pub(crate) fn poll_timeout(&mut self) -> Option<Timestamp> {
        if self.is_asleep() {
            return None;
        }

        iter::empty()
            .chain(self.inner.poll_timeout())
            .chain(self.inbox.next_transmit())
            .min()
    }
}

pub(crate) trait PollTimeout {
    fn poll_timeout(&mut self) -> Option<Timestamp>;
}

impl PollTimeout for RealClient {
    fn poll_timeout(&mut self) -> Option<Timestamp> {
        iter::empty()
            .chain(self.tunnel.alarm)
            .chain(self.tcp_dns_client.poll_timeout())
            .min()
    }
}

impl PollTimeout for RealGateway {
    fn poll_timeout(&mut self) -> Option<Timestamp> {
        self.tunnel.alarm
    }
}

impl PollTimeout for RealRelay {
    fn poll_timeout(&mut self) -> Option<Timestamp> {
        self.server.poll_timeout()
    }
}

pub(crate) trait ExecMutScope {
    type Guard;

    fn enter(&self) -> Self::Guard;
}

impl<T> Host<T>
where
    T: Clone,
{
    pub(crate) fn map<U>(
        &self,
        f: impl FnOnce(T, Option<Ipv4Addr>, Option<Ipv6Addr>) -> U,
        span: Span,
    ) -> Host<U> {
        Host {
            inner: span.in_scope(|| f(self.inner.clone(), self.ip4, self.ip6)),
            ip4: self.ip4,
            ip6: self.ip6,
            span,
            port: self.port,
            latency: self.latency,
            link: self.link,
            state: self.state,
            inbox: self.inbox.clone(),
        }
    }
}

/// The network: which host each address belongs to, the NAT devices hosts sit behind and the
/// links between them.
#[derive(Debug, Clone)]
pub(crate) struct RoutingTable {
    routes: IpNetworkTable<HostId>,
    nats: BTreeMap<Ipv4Addr, Nat>,
    /// The public address of the NAT device each host sits behind; relays have none.
    attachments: BTreeMap<HostId, Ipv4Addr>,
    /// The other end of each link interface's link, or `None` once the link is unplugged.
    links: BTreeMap<IpAddr, Option<IpAddr>>,
}

impl Default for RoutingTable {
    fn default() -> Self {
        Self {
            routes: IpNetworkTable::new(),
            nats: BTreeMap::default(),
            attachments: BTreeMap::default(),
            links: BTreeMap::default(),
        }
    }
}

impl RoutingTable {
    pub(crate) fn add_nat(&mut self, nat: Nat) -> bool {
        let ip = nat.ip4();
        if self.nats.contains_key(&ip) {
            return false;
        }

        self.nats.insert(ip, nat);

        true
    }

    /// Adds a host behind the NAT device with the public IPv4 address `nat`.
    pub(crate) fn add_host<T>(
        &mut self,
        id: impl Into<HostId>,
        host: &Host<T>,
        nat: Ipv4Addr,
    ) -> bool {
        let id = id.into();

        if !self.nats.contains_key(&nat) {
            return false;
        }

        if !self.add_routes(id, host) {
            return false;
        }

        self.attachments.insert(id, nat);

        true
    }

    /// Adds a relay, which is publicly reachable.
    pub(crate) fn add_relay<T>(&mut self, id: RelayId, host: &Host<T>) -> bool {
        self.add_routes(HostId::Relay(id), host)
    }

    fn add_routes<T>(&mut self, id: HostId, host: &Host<T>) -> bool {
        let interface_ips = interface_ips(host);
        assert!(
            !interface_ips.is_empty(),
            "Node must have at least one network IP"
        );

        if interface_ips.iter().any(|ip| self.contains(*ip)) {
            return false;
        }

        for ip in interface_ips {
            self.routes.insert(ip, id);
        }

        true
    }

    pub(crate) fn add_link(
        &mut self,
        (a, a_link): (HostId, LinkInterface),
        (b, b_link): (HostId, LinkInterface),
    ) {
        for (a_ip, b_ip) in a_link.ips().into_iter().zip(b_link.ips()) {
            self.routes.insert(a_ip, a);
            self.routes.insert(b_ip, b);
            self.links.insert(a_ip, Some(b_ip));
            self.links.insert(b_ip, Some(a_ip));
        }
    }

    /// Unplugs the link of `host`; the addresses of both ends stay but no longer reach anything.
    pub(crate) fn unplug_link(&mut self, host: impl Into<HostId>) {
        let host = host.into();
        let ends = self
            .links
            .iter()
            .filter(|(end, _)| self.host_by_ip(**end) == Some(host))
            .flat_map(|(end, other)| iter::once(*end).chain(*other))
            .collect::<Vec<_>>();

        for end in ends {
            self.links.insert(end, None);
        }
    }

    /// Whether a link connects `a` and `b`.
    pub(crate) fn linked(&self, a: impl Into<HostId>, b: impl Into<HostId>) -> bool {
        let (a, b) = (a.into(), b.into());

        self.links.iter().any(|(end, other)| {
            self.host_by_ip(*end) == Some(a)
                && other.is_some_and(|other| self.host_by_ip(other) == Some(b))
        })
    }

    pub(crate) fn is_link_address(&self, ip: IpAddr) -> bool {
        self.links.contains_key(&ip)
    }

    pub(crate) fn remove_host<T>(&mut self, host: &Host<T>) {
        let ips = interface_ips(host);
        assert!(!ips.is_empty(), "Node must have at least one network IP");

        for ip in ips {
            debug_assert!(self.contains(ip), "Cannot remove a non-existing host");

            self.routes.insert(ip, HostId::Stale);
        }
    }

    /// The public addresses of all NAT devices.
    pub(crate) fn nat_ips(&self) -> impl Iterator<Item = Ipv4Addr> + '_ {
        self.nats.keys().copied()
    }

    pub(crate) fn compliant_nat_ips(&self) -> impl Iterator<Item = Ipv4Addr> + '_ {
        self.nats
            .iter()
            .filter(|(_, nat)| matches!(nat.assignment, PortAssignment::Compliant))
            .map(|(ip, _)| *ip)
    }

    /// The edge and port assignment of each NAT device that two or more Clients sit behind.
    pub(crate) fn edges_shared_by_clients(
        &self,
    ) -> impl Iterator<Item = (EdgeConfig, &PortAssignment)> + '_ {
        self.nats.iter().filter_map(|(ip, nat)| {
            let clients = self
                .attachments
                .iter()
                .filter(|(id, attached)| matches!(id, HostId::Client(_)) && *attached == ip)
                .count();

            (clients >= 2).then(|| (nat.edge_config(), &nat.assignment))
        })
    }

    /// The hosts behind each overloading NAT device that two or more hosts sit behind.
    pub(crate) fn hosts_behind_shared_overloading_nats(
        &self,
    ) -> impl Iterator<Item = (Ipv4Addr, Vec<HostId>)> + '_ {
        self.nats.iter().filter_map(|(ip, nat)| {
            let PortAssignment::Overloading { .. } = nat.assignment else {
                return None;
            };
            let hosts = self
                .attachments
                .iter()
                .filter(|(_, attached)| *attached == ip)
                .map(|(id, _)| *id)
                .collect::<Vec<_>>();

            (hosts.len() >= 2).then_some((*ip, hosts))
        })
    }

    /// The destinations that two hosts behind the NAT device at `ip` both sent to from the same
    /// public port.
    pub(crate) fn shared_port_destinations(&self, ip: Ipv4Addr) -> BTreeSet<SocketAddr> {
        let Some(nat) = self.nats.get(&ip) else {
            return BTreeSet::new();
        };

        nat.bindings
            .iter()
            .array_combinations()
            .filter(|[a, b]| a.port == b.port && a.internal.ip() != b.internal.ip())
            .flat_map(|[a, b]| {
                a.sent_to
                    .keys()
                    .filter(|dst| b.sent_to.contains_key(dst))
                    .copied()
                    .collect::<Vec<_>>()
            })
            .collect()
    }

    /// The edge of a host behind a NAT device, i.e. a Client or a Gateway.
    pub(crate) fn edge_config(&self, id: impl Into<HostId>) -> EdgeConfig {
        self.nats[&self.attachments[&id.into()]].edge_config()
    }

    /// Passes a packet through the NAT devices of its sender and its receiver, or across the link
    /// between them.
    ///
    /// Returns the receiving host and the packet with the source it sees and the address it is
    /// delivered to, or `None` if the network drops the packet.
    pub(crate) fn route(
        &mut self,
        transmit: Transmit,
        now: Timestamp,
    ) -> Option<(HostId, Transmit)> {
        let src = transmit
            .src
            .expect("`src` should always be set in these tests");
        let dst = transmit.dst;

        match (self.links.get(&src.ip()), self.links.get(&dst.ip())) {
            (None, None) => {}
            (Some(Some(other)), Some(_)) if *other == dst.ip() => {
                let host = self.host_by_ip(dst.ip())?;

                return Some((host, transmit));
            }
            (Some(_), _) => {
                tracing::debug!(%src, %dst, "Dropping packet that a link does not carry");
                return None;
            }
            (None, Some(_)) => {
                tracing::debug!(%src, %dst, "Dropping packet that a link does not carry");
                return None;
            }
        }

        let src = match self.nat_of(src.ip()) {
            Some(nat) => nat.egress(src, dst, now),
            None => src,
        };

        let (host, delivered_to) = match self.deliver(src, dst, now) {
            Ok(Some(delivery)) => delivery,
            Ok(None) => {
                tracing::error!("Unhandled packet: {src} -> {dst}");
                return None;
            }
            Err(e) => {
                tracing::debug!(%src, %dst, "NAT dropped packet: {e:#}");
                return None;
            }
        };

        let transmit = Transmit {
            src: Some(src),
            dst: delivered_to,
            ..transmit
        };

        Some((host, transmit))
    }

    /// Returns the host a packet from `src` to `dst` is for and the address it is delivered to.
    fn deliver(
        &mut self,
        src: SocketAddr,
        dst: SocketAddr,
        now: Timestamp,
    ) -> Result<Option<(HostId, SocketAddr)>> {
        let nat_at_dst = match dst.ip() {
            IpAddr::V4(ip) => self.nats.get_mut(&ip),
            IpAddr::V6(_) => None,
        };

        if let Some(nat) = nat_at_dst {
            let internal = nat.ingress(src, dst, now)?;

            return Ok(self.host_by_ip(internal.ip()).map(|host| (host, internal)));
        }

        let Some(host) = self.host_by_ip(dst.ip()) else {
            return Ok(None);
        };

        let delivered_to = match self.attachments.get(&host) {
            Some(ip) => self
                .nats
                .get_mut(ip)
                .expect("attached NAT exists")
                .ingress(src, dst, now)?,
            None => dst,
        };

        Ok(Some((host, delivered_to)))
    }

    /// The NAT device that the host with the address `ip` sits behind, if any.
    fn nat_of(&mut self, ip: IpAddr) -> Option<&mut Nat> {
        let host = self.host_by_ip(ip)?;
        let nat_ip = self.attachments.get(&host)?;

        self.nats.get_mut(nat_ip)
    }

    pub(crate) fn contains(&self, ip: impl Into<IpNetwork>) -> bool {
        self.routes.exact_match(ip).is_some()
    }

    pub(crate) fn host_by_ip(&self, ip: IpAddr) -> Option<HostId> {
        self.routes.exact_match(ip).copied()
    }
}

/// When each link delivered a packet, by sending and receiving host.
#[derive(Debug, Default)]
pub(crate) struct LinkTraffic {
    deliveries: BTreeMap<(HostId, HostId), Vec<Timestamp>>,
}

impl LinkTraffic {
    pub(crate) fn record(&mut self, from: HostId, to: HostId, at: Timestamp) {
        self.deliveries.entry((from, to)).or_default().push(at);
    }

    /// Whether a link delivered packets from `a` to `b` and from `b` to `a` within `window`.
    pub(crate) fn delivered_both_ways(
        &self,
        a: impl Into<HostId>,
        b: impl Into<HostId>,
        window: impl RangeBounds<Timestamp>,
    ) -> bool {
        let (a, b) = (a.into(), b.into());

        [(a, b), (b, a)].iter().all(|direction| {
            self.deliveries
                .get(direction)
                .is_some_and(|deliveries| deliveries.iter().any(|at| window.contains(at)))
        })
    }
}

fn interface_ips<T>(host: &Host<T>) -> Vec<IpAddr> {
    iter::empty()
        .chain(host.ip4.map(IpAddr::from))
        .chain(host.ip6.map(IpAddr::from))
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, PartialOrd, Ord, Eq, Hash)]
pub(crate) enum HostId {
    Client(ClientId),
    Gateway(GatewayId),
    Relay(RelayId),
    Stale,
}

impl From<RelayId> for HostId {
    fn from(v: RelayId) -> Self {
        Self::Relay(v)
    }
}

impl From<GatewayId> for HostId {
    fn from(v: GatewayId) -> Self {
        Self::Gateway(v)
    }
}

impl From<ClientId> for HostId {
    fn from(v: ClientId) -> Self {
        Self::Client(v)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NAT_IP: Ipv4Addr = Ipv4Addr::new(203, 0, 113, 1);
    const SERVER_1: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(198, 51, 100, 1)), 3478);
    const SERVER_2: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(198, 51, 100, 2)), 3478);
    const HOST_1: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1)), 52625);
    const HOST_2: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 2)), 52625);
    /// Keeps the internal port on the first two new mappings.
    const SEED: u64 = 1;
    const EXPIRY: Expiry = Expiry {
        timeout: Duration::from_secs(30),
        inbound_refreshes: false,
    };

    const T0: Timestamp = Timestamp::UNIX_EPOCH;

    #[test]
    fn new_mapping_keeps_internal_port() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Compliant,
        );

        let public = nat.egress(HOST_1, SERVER_1, T0);

        assert_eq!(public, SocketAddr::new(NAT_IP.into(), HOST_1.port()));
    }

    #[test]
    fn port_held_by_live_mapping_is_not_reused() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Compliant,
        );

        let first = nat.egress(HOST_1, SERVER_1, T0);
        let second = nat.egress(HOST_2, SERVER_1, T0);

        assert_eq!(first.port(), HOST_1.port());
        assert_ne!(second.port(), HOST_2.port());
    }

    #[test]
    fn endpoint_independent_mapping_reuses_public_socket() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Compliant,
        );

        let to_server_1 = nat.egress(HOST_1, SERVER_1, T0);
        let to_server_2 = nat.egress(HOST_1, SERVER_2, T0);

        assert_eq!(to_server_1, to_server_2);
    }

    #[test]
    fn endpoint_dependent_mapping_mints_public_socket_per_destination() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointDependent,
            FilterMode::PortRestricted,
            EXPIRY,
            PortAssignment::Compliant,
        );

        let to_server_1 = nat.egress(HOST_1, SERVER_1, T0);
        let to_server_2 = nat.egress(HOST_1, SERVER_2, T0);

        assert_ne!(to_server_1, to_server_2);
    }

    #[test]
    fn expired_mapping_frees_its_port() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Compliant,
        );

        nat.egress(HOST_1, SERVER_1, T0);
        let public = nat.egress(HOST_2, SERVER_1, T0 + EXPIRY.timeout);

        assert_eq!(public.port(), HOST_2.port());
    }

    #[test]
    fn overloading_keeps_internal_port_held_by_another_mapping() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Overloading { seed: SEED },
        );

        let first = nat.egress(HOST_1, SERVER_1, T0);
        let second = nat.egress(HOST_2, SERVER_1, T0);

        assert_eq!(first, second);
    }

    #[test]
    fn overloading_delivers_inbound_to_last_sender() {
        let mut nat = Nat::new(
            NAT_IP,
            Mapping::EndpointIndependent,
            FilterMode::Open,
            EXPIRY,
            PortAssignment::Overloading { seed: SEED },
        );

        let public = nat.egress(HOST_1, SERVER_1, T0);
        nat.egress(HOST_2, SERVER_1, T0 + Duration::from_secs(1));
        let internal = nat
            .ingress(SERVER_1, public, T0 + Duration::from_secs(2))
            .unwrap();

        assert_eq!(internal, HOST_2);
    }
}
