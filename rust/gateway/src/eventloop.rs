use anyhow::{Context as _, ErrorExt, Result};
use bin_shared::{TunDeviceManager, signals};
use dns_types::DomainName;
use futures::FutureExt as _;
use telemetry::analytics;

use clock::Clock;
use hickory_resolver::TokioResolver;
use hickory_resolver::config::ResolveHosts;
use hickory_resolver::lookup::Lookup;
use hickory_resolver::proto::rr::{Name, RecordType};
use portal_socket::{PortalSocket, PublicKeyParam};
use std::collections::BTreeSet;
use std::future::{self, Future, poll_fn};
use std::net::{IpAddr, SocketAddr, SocketAddrV4, SocketAddrV6};
use std::ops::ControlFlow;
use std::pin::pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use std::{io, mem};
use tokio::sync::mpsc;
use tunnel::messages::gateway::{
    Authorization, ClientIceCandidates, ClientsIceCandidates, EgressMessages, IngressMessages,
    InitGateway, PublicKeyChanged, RejectAccess,
};
use tunnel::messages::{self, RelaysPresence, SnownetCapabilities};
use tunnel::{
    GatewayEvent, GatewayTunnel, IPV4_TUNNEL, IPV6_TUNNEL, IpConfig, ResolveDnsRequest, TunnelError,
};

use crate::{RELEASE, account_slug};

/// How long we allow a DNS resolution via hickory.
const DNS_RESOLUTION_TIMEOUT: Duration = Duration::from_secs(10);

/// How long we allow the lookup of one record type, so that one stalled type
/// still leaves time to use the answers of the other within [`DNS_RESOLUTION_TIMEOUT`].
const DNS_RECORD_TIMEOUT: Duration = Duration::from_secs(5);

pub struct Eventloop {
    clock: Clock,
    // Tunnel is `Option` because we need to take ownership on shutdown.
    tunnel: Option<GatewayTunnel>,
    tun_device_manager: TunDeviceManager,
    resolver: TokioResolver,

    /// Flow-log spool root.
    flow_logs_dir: std::path::PathBuf,

    /// The `--flow-logs` flag.
    local_flow_logs: bool,

    account_slug: account_slug::Cache,

    metrics_exporter: otel_metrics_export::Exporter,
    uptime: otel_instruments::Uptime,

    resolve_tasks: futures_bounded::FuturesTupleSet<
        Result<Vec<IpAddr>, Arc<anyhow::Error>>,
        ResolveDnsRequest,
    >,
    portal_event_rx: mpsc::Receiver<Result<PortalEvent, portal_socket::Error>>,
    portal_thread: async_runtime::ThreadOutput<()>,
    portal_cmd_tx: mpsc::Sender<PortalCommand>,

    sigint: signals::Terminate,

    logged_permission_denied: bool,

    dns_lookup_duration: opentelemetry::metrics::Histogram<f64>,
}

enum PortalCommand {
    Connect(PublicKeyParam),
    Send(EgressMessages),
    Close,
}

/// An update from the portal connection task to the main event-loop.
enum PortalEvent {
    Message(IngressMessages),
    /// The portal connection (re)established.
    Connected,
    /// The portal connection dropped and is being re-established.
    Disconnected,
}

impl Eventloop {
    pub(crate) fn new(
        clock: Clock,
        tunnel: GatewayTunnel,
        portal: PortalSocket<EgressMessages, IngressMessages, PublicKeyParam>,
        tun_device_manager: TunDeviceManager,
        flow_logs_dir: std::path::PathBuf,
        local_flow_logs: bool,
        account_slug: account_slug::Cache,
        metrics_exporter: otel_metrics_export::Exporter,
    ) -> Result<Self> {
        let (portal_event_tx, portal_event_rx) = mpsc::channel(128);
        let (portal_cmd_tx, portal_cmd_rx) = mpsc::channel(128);

        let public_key = PublicKeyParam(tunnel.public_key().to_bytes());
        let portal_resolver = dns_resolver()?;
        let portal_thread = async_runtime::spawn_thread("fz-portal", move || {
            portal_socket_event_loop(
                portal,
                public_key,
                portal_event_tx,
                portal_cmd_rx,
                portal_resolver,
            )
        });

        let uptime = otel_instruments::Uptime::new(clock.now());
        Ok(Self {
            clock,
            tunnel: Some(tunnel),
            tun_device_manager,
            resolver: dns_resolver()?,
            flow_logs_dir,
            local_flow_logs,
            account_slug,
            uptime,
            metrics_exporter,
            resolve_tasks: futures_bounded::FuturesTupleSet::new(
                || futures_bounded::Delay::tokio(DNS_RESOLUTION_TIMEOUT),
                1000,
            ),
            logged_permission_denied: false,
            dns_lookup_duration: otel_instruments::dns_lookup_duration(),
            portal_event_rx,
            portal_thread,
            portal_cmd_tx,
            sigint: signals::Terminate::new()?,
        })
    }
}

enum CombinedEvent {
    SigIntTerm,
    Tunnel(Result<GatewayEvent, TunnelError>),
    Portal(Option<Result<PortalEvent, portal_socket::Error>>),
    PortalThreadStopped(Result<()>),
    DomainResolved((Result<Vec<IpAddr>, Arc<anyhow::Error>>, ResolveDnsRequest)),
    Clock(clock::Alarm),
}

impl Eventloop {
    pub async fn run(mut self) -> Result<()> {
        loop {
            match self.tick().await {
                Ok(ControlFlow::Continue(())) => continue,
                Ok(ControlFlow::Break(())) => {
                    self.shut_down_tunnel().await?;
                    self.flush_metrics().await;

                    return Ok(());
                }
                Err(e) => {
                    // Ignore shutdown error here to not obscure the original error.
                    let _ = self.shut_down_tunnel().await;
                    self.flush_metrics().await;

                    return Err(e);
                }
            }
        }
    }

    /// Performs a final flush of all metrics recorded up until now.
    ///
    /// This function consumes `self` and only retains the handle to the portal thread and the thread exporter.
    /// Everything else is dropped at the end of this function which triggers a series of shutdown behaviour, including the final metrics flush.
    /// The returned future waits until that flush has completed.
    fn flush_metrics(mut self) -> impl Future<Output = ()> {
        self.uptime.record(self.clock.now(), Duration::ZERO);

        let portal_thread = self.portal_thread;
        let metrics_exporter = self.metrics_exporter;

        async move {
            let _ = portal_thread.await;
            metrics_exporter.await;
        }
    }

    pub async fn tick(&mut self) -> Result<ControlFlow<(), ()>> {
        match future::poll_fn(|cx| self.next_event(cx)).await {
            CombinedEvent::Tunnel(event) => {
                self.handle_tunnel_event(event).await?;

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::Portal(Some(Ok(PortalEvent::Message(msg)))) => {
                self.handle_portal_message(msg).await?;

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::Portal(Some(Ok(PortalEvent::Connected))) => {
                if let Some(tunnel) = self.tunnel.as_mut() {
                    tunnel.state_mut().set_portal_connected(true);
                }

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::Portal(Some(Ok(PortalEvent::Disconnected))) => {
                if let Some(tunnel) = self.tunnel.as_mut() {
                    tunnel.state_mut().set_portal_connected(false);
                }

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::Portal(None) => Err(anyhow::Error::msg(
                "portal socket task stopped unexpectedly",
            )),
            CombinedEvent::Portal(Some(Err(e))) => Err(e).context("Failed to login to portal"),
            CombinedEvent::PortalThreadStopped(Ok(())) => {
                Err(anyhow::Error::msg("Portal thread stopped"))
            }
            CombinedEvent::PortalThreadStopped(Err(e)) => Err(e),
            CombinedEvent::DomainResolved((result, req)) => {
                let now = self.clock.now();
                let Some(tunnel) = self.tunnel.as_mut() else {
                    tracing::debug!("Ignoring DNS resolution result during shutdown");

                    return Ok(ControlFlow::Continue(()));
                };
                if let Err(e) = tunnel.state_mut().handle_domain_resolved(req, result, now) {
                    tracing::warn!("Failed to set DNS resource NAT: {e:#}");
                };

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::Clock(clock::Alarm { now, late_by }) => {
                self.uptime.record(now, late_by);

                if late_by >= Duration::from_secs(30) {
                    tracing::info!(?late_by, "Event loop ran late");
                }

                if let Some(tunnel) = self.tunnel.as_mut() {
                    tunnel.handle_timeout(now);
                }

                Ok(ControlFlow::Continue(()))
            }
            CombinedEvent::SigIntTerm => {
                tracing::info!("Received SIGINT/SIGTERM");

                self.portal_cmd_tx.send(PortalCommand::Close).await?;

                Ok(ControlFlow::Break(()))
            }
        }
    }

    fn next_event(&mut self, cx: &mut Context<'_>) -> Poll<CombinedEvent> {
        if let Poll::Ready(event) = self.clock.poll_alarm(cx) {
            return Poll::Ready(CombinedEvent::Clock(event));
        }

        if let Poll::Ready(event) = self.portal_event_rx.poll_recv(cx) {
            return Poll::Ready(CombinedEvent::Portal(event));
        }

        if let Poll::Ready(e) = self.metrics_exporter.poll_thread_stopped(cx) {
            tracing::info!("Metrics export stopped: {e:#}");
        }

        if let Poll::Ready(result) = self.portal_thread.poll_unpin(cx) {
            return Poll::Ready(CombinedEvent::PortalThreadStopped(result));
        }

        if let Poll::Ready((result, trigger)) = self.resolve_tasks.poll_unpin(cx) {
            let result = result.unwrap_or_else(|e| {
                Err(Arc::new(
                    anyhow::Error::new(e).context("DNS resolution timed out"),
                ))
            });

            return Poll::Ready(CombinedEvent::DomainResolved((result, trigger)));
        }

        if let Poll::Ready(()) = self.sigint.poll_recv(cx) {
            return Poll::Ready(CombinedEvent::SigIntTerm);
        }

        let now = self.clock.now();
        if let Some(tunnel) = self.tunnel.as_mut() {
            if let Poll::Ready(event) = tunnel.poll_next_event(cx, now) {
                return Poll::Ready(CombinedEvent::Tunnel(event));
            }

            // Nothing to do until the tunnel's next deadline: ask once, then suspend.
            self.clock.set_alarm(cx, tunnel.next_timeout(now));
        }

        Poll::Pending
    }

    async fn shut_down_tunnel(&mut self) -> Result<()> {
        let now = self.clock.now();
        let Some(tunnel) = self.tunnel.take() else {
            tracing::debug!("Tunnel has already been shut down");

            return Ok(());
        };

        tunnel
            .shut_down(now)
            .await
            .context("Failed to shutdown tunnel")?;

        Ok(())
    }

    async fn handle_tunnel_event(
        &mut self,
        event: Result<GatewayEvent, TunnelError>,
    ) -> Result<()> {
        match event {
            Ok(GatewayEvent::AddedIceCandidates {
                conn_id: client,
                candidates,
            }) => {
                self.portal_cmd_tx
                    .send(PortalCommand::Send(EgressMessages::BroadcastIceCandidates(
                        ClientsIceCandidates {
                            client_ids: vec![client],
                            candidates,
                        },
                    )))
                    .await?;
            }
            Ok(GatewayEvent::RemovedIceCandidates {
                conn_id: client,
                candidates,
            }) => {
                self.portal_cmd_tx
                    .send(PortalCommand::Send(
                        EgressMessages::BroadcastInvalidatedIceCandidates(ClientsIceCandidates {
                            client_ids: vec![client],
                            candidates,
                        }),
                    ))
                    .await?;
            }
            Ok(GatewayEvent::ResolveDns(setup_nat)) => {
                if self
                    .resolve_tasks
                    .try_push(self.resolve(setup_nat.domain().clone()), setup_nat)
                    .is_err()
                {
                    tracing::warn!("Too many dns resolution requests, dropping existing one");
                };
            }
            Ok(GatewayEvent::NoRelays { excluded_relay_ids }) => {
                self.portal_cmd_tx
                    .send(PortalCommand::Send(EgressMessages::NoRelays {
                        excluded_relay_ids,
                    }))
                    .await
                    .context("Failed to send message to portal")?;
            }
            Ok(GatewayEvent::SocketTaken) => {
                let now = self.clock.now();
                let Some(tunnel) = self.tunnel.as_mut() else {
                    return Ok(());
                };

                let old_key = tunnel.public_key();
                tunnel.reset_on_new_port(now);
                let public_key = tunnel.public_key();

                if public_key != old_key {
                    self.portal_cmd_tx
                        .send(PortalCommand::Connect(PublicKeyParam(
                            public_key.to_bytes(),
                        )))
                        .await
                        .context("Failed to connect portal-socket")?;
                }
            }
            Err(error) => self.handle_tunnel_error(error)?,
        }

        Ok(())
    }

    fn handle_tunnel_error(&mut self, mut e: TunnelError) -> Result<()> {
        for e in e.drain() {
            if e.any_downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::PermissionDenied)
            {
                if !mem::replace(&mut self.logged_permission_denied, true) {
                    tracing::info!(
                        "Encountered `PermissionDenied` IO error. Check your local firewall rules to allow outbound STUN/TURN/WireGuard and general UDP traffic."
                    )
                }

                continue;
            }

            if e.any_is::<tunnel::UdpSocketThreadStopped>()
                || e.any_is::<tunnel::DnsResolverThreadStopped>()
                || e.any_is::<tunnel::TunChannelClosed>()
                || e.any_is::<socket_factory::RoutingLoopPreventionFailed>()
            {
                return Err(e);
            }

            if let Some(u) = e.any_downcast_ref::<tunnel::DroppedPacket>() {
                tracing::debug!(src = %u.source(), dst = %u.destination(), proto = %u.proto(), "{e:#}");
                continue;
            }

            tracing::debug!("Tunnel error: {e:#}");
        }

        Ok(())
    }

    async fn handle_portal_message(&mut self, msg: IngressMessages) -> Result<()> {
        let now = self.clock.now();
        let Some(tunnel) = self.tunnel.as_mut() else {
            tracing::debug!(?msg, "Ignoring portal message during shutdown");

            return Ok(());
        };
        match msg {
            IngressMessages::CreateAuthorization(msg) => {
                let token = &msg.flow_logs_ingest_token;

                if token.claims().uploads_enabled {
                    match flow_log_writer::write_token(&self.flow_logs_dir, token.as_str())
                        .context("Failed to persist flow-log ingest token")
                    {
                        Ok(()) => {}
                        Err(e)
                            if e.any_downcast_ref::<std::io::Error>()
                                .is_some_and(|io| io.kind() == std::io::ErrorKind::StorageFull) =>
                        {
                            tracing::debug!("{e:#}");
                        }
                        Err(e) => {
                            tracing::warn!("{e:#}");
                        }
                    }
                }

                tunnel.state_mut().create_authorization(
                    msg.client,
                    msg.client_ice_credentials,
                    msg.gateway_ice_credentials,
                    msg.expires_at,
                    msg.resource,
                    msg.use_frostlink,
                    now,
                    msg.flow_logs_ingest_token,
                );

                self.portal_cmd_tx
                    .send(PortalCommand::Send(EgressMessages::AuthorizationCreated {
                        reference: msg.reference,
                    }))
                    .await?;
            }
            IngressMessages::IceCandidates(ClientIceCandidates {
                client_id,
                candidates,
            }) => {
                for candidate in candidates {
                    tunnel
                        .state_mut()
                        .add_ice_candidate(client_id, candidate, now);
                }
            }
            IngressMessages::InvalidateIceCandidates(ClientIceCandidates {
                client_id,
                candidates,
            }) => {
                for candidate in candidates {
                    tunnel
                        .state_mut()
                        .remove_ice_candidate(client_id, candidate, now);
                }
            }
            IngressMessages::RejectAccess(RejectAccess {
                client_id,
                resource_id,
            }) => {
                tunnel
                    .state_mut()
                    .remove_access(&client_id, &resource_id, now);
            }
            IngressMessages::PublicKeyChanged(PublicKeyChanged {
                client_id,
                public_key,
            }) => {
                tunnel
                    .state_mut()
                    .handle_public_key_changed(client_id, public_key, now);
            }
            IngressMessages::RelaysPresence(RelaysPresence {
                disconnected_ids,
                connected,
            }) => tunnel.state_mut().update_relays(
                BTreeSet::from_iter(disconnected_ids),
                tunnel::turn(&connected),
                now,
            ),
            IngressMessages::Init(InitGateway {
                interface,
                account_slug,
                relays,
                authorizations,
                flow_logs,
            }) => {
                telemetry::set_account_slug(account_slug.clone());

                if let Err(e) = self.account_slug.set(&account_slug) {
                    tracing::debug!("Failed to cache account slug: {e:#}");
                }

                analytics::identify(RELEASE.to_owned(), account_slug, None, None);

                tunnel
                    .state_mut()
                    .set_flow_logs_enabled(flow_logs.upload_enabled() || self.local_flow_logs);

                match flow_log_upload::configure_uploads(
                    &self.flow_logs_dir,
                    &flow_logs.api_url,
                    flow_logs.upload_interval_secs,
                    flow_logs.upload_batch_size,
                )
                .context("Failed to persist flow-log upload config")
                {
                    Ok(()) => {}
                    Err(e)
                        if e.any_downcast_ref::<std::io::Error>()
                            .is_some_and(|io| io.kind() == std::io::ErrorKind::StorageFull) =>
                    {
                        tracing::debug!("{e:#}");
                    }
                    Err(e) => {
                        tracing::warn!("{e:#}");
                    }
                }

                tunnel
                    .state_mut()
                    .update_relays(BTreeSet::default(), tunnel::turn(&relays), now);
                tunnel.state_mut().update_tun_device(IpConfig {
                    v4: interface.ipv4,
                    v6: interface.ipv6,
                });
                tunnel
                    .state_mut()
                    .retain_authorizations(messages::group_authorizations_by_client(
                        &authorizations,
                    ));
                for Authorization {
                    client_id: cid,
                    resource_id: rid,
                    expires_at,
                } in authorizations
                {
                    if let Err(e) = tunnel
                        .state_mut()
                        .update_access_authorization_expiry(cid, rid, expires_at, now)
                    {
                        tracing::debug!(%cid, %rid, "Failed to update access authorization: {e:#}");
                    }
                }

                let tun_ip_stack = self
                    .tun_device_manager
                    .set_ips(interface.ipv4, interface.ipv6)
                    .await
                    .context("Failed to set TUN interface IPs")?;

                tracing::debug!(stack = %tun_ip_stack, "Initialized TUN device");

                let routes = match tun_ip_stack {
                    bin_shared::TunIpStack::V4Only => vec![IPV4_TUNNEL.into()],
                    bin_shared::TunIpStack::V6Only => vec![IPV6_TUNNEL.into()],
                    bin_shared::TunIpStack::Dual => vec![IPV4_TUNNEL.into(), IPV6_TUNNEL.into()],
                };

                self.tun_device_manager
                    .set_routes(routes)
                    .await
                    .context("Failed to set TUN routes")?;

                let ipv4_socket = SocketAddr::V4(SocketAddrV4::new(interface.ipv4, 53535));
                let ipv6_socket = SocketAddr::V6(SocketAddrV6::new(interface.ipv6, 53535, 0, 0));

                let addresses = match tun_ip_stack {
                    bin_shared::TunIpStack::V4Only => vec![ipv4_socket],
                    bin_shared::TunIpStack::V6Only => vec![ipv6_socket],
                    bin_shared::TunIpStack::Dual => vec![ipv4_socket, ipv6_socket],
                };

                let mut attempts = std::iter::repeat_n(addresses, 3);

                loop {
                    let Some(attempt) = attempts.next() else {
                        anyhow::bail!("Failed to bind DNS servers on TUN interface");
                    };

                    match tunnel.rebind_dns(attempt) {
                        Ok(()) => break,
                        Err(mut e) => {
                            for e in e.drain() {
                                tracing::debug!("Failed to bind DNS server: {e:#}")
                            }
                        }
                    }

                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }
            IngressMessages::ResourceUpdated(resource_description) => {
                tunnel.state_mut().update_resource(resource_description);
            }
            IngressMessages::MetricsConfig(metrics) => self.metrics_exporter.configure(
                metrics.endpoint.as_deref(),
                metrics.export_interval_secs,
                metrics.token,
                metrics.patterns,
            ),
        }

        Ok(())
    }

    fn resolve(
        &self,
        domain: DomainName,
    ) -> impl Future<Output = Result<Vec<IpAddr>, Arc<anyhow::Error>>> + use<> {
        let resolver = self.resolver.clone();
        let dns_lookup_duration = self.dns_lookup_duration.clone();

        async move {
            Ok(resolve_ips(&resolver, &dns_lookup_duration, &domain, DNS_RECORD_TIMEOUT).await)
        }
    }
}

/// Resolves `A` and `AAAA` as two independent lookups, so that each is recorded with its
/// own query-type and response-code attributes and one that stalls does not hold up the other.
async fn resolve_ips(
    resolver: &TokioResolver,
    dns_lookup_duration: &opentelemetry::metrics::Histogram<f64>,
    domain: &DomainName,
    record_timeout: Duration,
) -> Vec<IpAddr> {
    let ipv4 = resolve_record(
        resolver,
        dns_lookup_duration,
        domain,
        RecordType::A,
        record_timeout,
    );
    let ipv6 = resolve_record(
        resolver,
        dns_lookup_duration,
        domain,
        RecordType::AAAA,
        record_timeout,
    );

    let (ipv4, ipv6) = futures::future::join(ipv4, ipv6).await;

    ipv4.into_iter().chain(ipv6).collect()
}

/// Performs a single recursive DNS lookup against the upstream resolver, recording
/// its duration with `dns.question.type` and `dns.response.code` attributes.
async fn resolve_record(
    resolver: &TokioResolver,
    dns_lookup_duration: &opentelemetry::metrics::Histogram<f64>,
    domain: &DomainName,
    record_type: RecordType,
    timeout: Duration,
) -> Vec<IpAddr> {
    let mut name = match Name::from_ascii(domain.to_string()) {
        Ok(name) => name,
        Err(e) => {
            tracing::debug!(%domain, "Invalid domain name: {e}");

            return Vec::new();
        }
    };

    // Resource domains are absolute: the system's search domains must not apply to them.
    name.set_fqdn(true);

    let started_at = Instant::now();
    let Ok(result) = tokio::time::timeout(timeout, resolver.lookup(name, record_type)).await else {
        tracing::debug!(%domain, %record_type, "DNS lookup timed out");

        return Vec::new();
    };

    dns_lookup_duration.record(
        started_at.elapsed().as_secs_f64(),
        &crate::otel::attr::dns_lookup(record_type, &result),
    );

    match result {
        Ok(lookup) => lookup_to_ips(&lookup).collect(),
        Err(e) => {
            tracing::debug!(%domain, %record_type, "DNS lookup failed: {e}");

            Vec::new()
        }
    }
}

/// Builds a DNS resolver backed by the system's configuration.
///
/// Its connections are driven by the runtime it is used on, so every thread needs its own.
fn dns_resolver() -> Result<TokioResolver> {
    let mut resolver_builder = TokioResolver::builder_tokio()?;
    resolver_builder.options_mut().cache_size = 512;
    resolver_builder.options_mut().use_hosts_file = ResolveHosts::Always;

    let resolver = resolver_builder
        .build()
        .context("Failed to build DNS resolver")?;

    Ok(resolver)
}

async fn portal_socket_event_loop(
    mut portal: PortalSocket<EgressMessages, IngressMessages, PublicKeyParam>,
    mut public_key: PublicKeyParam,
    event_tx: mpsc::Sender<Result<PortalEvent, portal_socket::Error>>,
    mut cmd_rx: mpsc::Receiver<PortalCommand>,
    resolver: TokioResolver,
) {
    use futures::future::Either;
    use futures::future::select;

    let ips = resolve_portal_host_ips(&resolver, portal.host()).await;
    portal.connect(ips, Duration::ZERO, public_key.clone());

    loop {
        match select(poll_fn(|cx| portal.poll(cx)), pin!(cmd_rx.recv())).await {
            Either::Left((Ok(portal_socket::Event::Message { msg, .. }), _)) => {
                if event_tx.send(Ok(PortalEvent::Message(msg))).await.is_err() {
                    tracing::debug!("Event channel closed: exiting portal-socket event-loop");
                    break;
                }
            }
            Either::Left((Ok(portal_socket::Event::Closed), _)) => {
                tracing::debug!("Portal connection closed: exiting portal-socket event-loop");
                break;
            }
            Either::Left((
                Ok(portal_socket::Event::Hiccup {
                    backoff,
                    max_elapsed_time,
                    error,
                }),
                _,
            )) => {
                tracing::info!(
                    ?backoff,
                    ?max_elapsed_time,
                    body = portal_socket::http_error_body(&error).map(tracing::field::display),
                    "Hiccup in portal connection: {error:#}"
                );

                let _ = event_tx.send(Ok(PortalEvent::Disconnected)).await;

                let ips = resolve_portal_host_ips(&resolver, portal.host()).await;
                portal.connect(ips, backoff, public_key.clone());
            }
            Either::Left((Ok(portal_socket::Event::Connected), _)) => {
                if let Err(portal_socket::NotConnected(msg)) = portal.send(
                    EgressMessages::SetSnownetCapabilities(SnownetCapabilities::LOCAL),
                ) {
                    tracing::debug!(?msg, "Failed to send snownet capabilities: Not connected");
                }

                let _ = event_tx.send(Ok(PortalEvent::Connected)).await;
            }
            Either::Left((Err(e), _)) => {
                let _ = event_tx.send(Err(e)).await; // We don't care about the result because we are exiting anyway.

                break;
            }
            Either::Right((Some(PortalCommand::Connect(key)), _)) => {
                public_key = key;

                let ips = resolve_portal_host_ips(&resolver, portal.host()).await;
                portal.connect(ips, Duration::ZERO, public_key.clone());
            }
            Either::Right((Some(PortalCommand::Send(msg)), _)) => match portal.send(msg) {
                Ok(()) => {}
                Err(portal_socket::NotConnected(msg)) => {
                    tracing::debug!(?msg, "Failed to send message to portal: Not connected")
                }
            },
            Either::Right((Some(PortalCommand::Close), _)) => {
                let _ = portal.close();
            }
            Either::Right((None, _)) => {
                tracing::debug!("Command channel closed: exiting portal-socket event-loop");
                break;
            }
        }
    }
}

fn lookup_to_ips(lookup: &Lookup) -> impl Iterator<Item = IpAddr> + '_ {
    lookup
        .answers()
        .iter()
        .filter_map(|record| record.data.ip_addr())
}

async fn resolve_portal_host_ips(resolver: &TokioResolver, host: String) -> Vec<IpAddr> {
    resolver
        .lookup_ip(host.clone())
        .await
        .context("Failed to lookup portal host")
        .inspect_err(|e| tracing::debug!(%host, "{e:#}"))
        .map(|ips| ips.iter().collect())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;
    use std::sync::Mutex;

    use hickory_resolver::config::{NameServerConfig, ResolverConfig};
    use hickory_resolver::net::runtime::TokioRuntimeProvider;
    use hickory_resolver::proto::op::{Message, OpCode, ResponseCode};
    use hickory_resolver::proto::rr::rdata::A;
    use hickory_resolver::proto::rr::{RData, Record};
    use tokio::net::UdpSocket;

    use super::*;

    const RESOURCE: &str = "download.httpbin.";
    const RESOURCE_IP: Ipv4Addr = Ipv4Addr::new(172, 21, 0, 101);

    #[tokio::test]
    async fn does_not_append_search_domains_to_resources() {
        let (resolver, queries) = stub_resolver(None).await;
        let domain = DomainName::vec_from_str("download.httpbin").unwrap();

        let ipv4 = resolve_record(
            &resolver,
            &histogram(),
            &domain,
            RecordType::A,
            DNS_RECORD_TIMEOUT,
        )
        .await;
        let ipv6 = resolve_record(
            &resolver,
            &histogram(),
            &domain,
            RecordType::AAAA,
            DNS_RECORD_TIMEOUT,
        )
        .await;

        assert_eq!(ipv4, vec![IpAddr::V4(RESOURCE_IP)]);
        assert!(ipv6.is_empty());
        assert_eq!(
            *queries.lock().unwrap(),
            vec![
                (RESOURCE.to_owned(), RecordType::A),
                (RESOURCE.to_owned(), RecordType::AAAA)
            ]
        );
    }

    #[tokio::test]
    async fn returns_ipv4_when_ipv6_lookup_stalls() {
        let (resolver, _) = stub_resolver(Some(RecordType::AAAA)).await;
        let domain = DomainName::vec_from_str("download.httpbin").unwrap();

        let ips = tokio::time::timeout(
            Duration::from_secs(4),
            resolve_ips(&resolver, &histogram(), &domain, Duration::from_secs(1)),
        )
        .await
        .unwrap();

        assert_eq!(ips, vec![IpAddr::V4(RESOURCE_IP)]);
    }

    fn histogram() -> opentelemetry::metrics::Histogram<f64> {
        opentelemetry::global::meter("test")
            .f64_histogram("test")
            .build()
    }

    /// Starts a DNS server on localhost that answers `A` for [`RESOURCE`] and
    /// nothing else, and a resolver that uses it with `search.test` as search domain.
    ///
    /// Queries of type `unanswered` get no response at all.
    async fn stub_resolver(
        unanswered: Option<RecordType>,
    ) -> (TokioResolver, Arc<Mutex<Vec<(String, RecordType)>>>) {
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let port = socket.local_addr().unwrap().port();
        let queries = Arc::new(Mutex::new(Vec::new()));

        tokio::spawn({
            let queries = queries.clone();

            async move {
                let mut buf = [0u8; 512];

                loop {
                    let (len, from) = socket.recv_from(&mut buf).await.unwrap();
                    let request = Message::from_vec(&buf[..len]).unwrap();
                    let query = request.queries[0].clone();
                    let name = query.name().to_string();

                    queries
                        .lock()
                        .unwrap()
                        .push((name.clone(), query.query_type()));

                    if Some(query.query_type()) == unanswered {
                        continue;
                    }

                    let mut response = Message::response(request.metadata.id, OpCode::Query);
                    response.add_query(query.clone());

                    match (name.as_str(), query.query_type()) {
                        (RESOURCE, RecordType::A) => {
                            response.add_answer(Record::from_rdata(
                                query.name().clone(),
                                60,
                                RData::A(A(RESOURCE_IP)),
                            ));
                        }
                        (RESOURCE, _) => {}
                        _ => response.metadata.response_code = ResponseCode::NXDomain,
                    }

                    socket
                        .send_to(&response.to_vec().unwrap(), from)
                        .await
                        .unwrap();
                }
            }
        });

        let mut name_server = NameServerConfig::udp(IpAddr::V4(Ipv4Addr::LOCALHOST));
        name_server.connections[0].port = port;

        let config = ResolverConfig::from_parts(
            None,
            vec![Name::from_ascii("search.test.").unwrap()],
            vec![name_server],
        );
        let resolver = TokioResolver::builder_with_config(config, TokioRuntimeProvider::default())
            .build()
            .unwrap();

        (resolver, queries)
    }
}
