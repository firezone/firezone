use crate::{
    dns::{self, device_slug, is_in_device_domain},
    expiring_map::{self, ExpiringMap},
    messages::client::FailReason,
};
use dns_types::DomainName;
use fast_random_state::FastRandomState;
use jiff::{SignedDuration, Timestamp};
use smallvec::{SmallVec, smallvec};
use std::{
    collections::{HashMap, VecDeque},
    iter,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
};

/// How long to wait for the portal to answer a query before giving up.
const QUERY_TIMEOUT: SignedDuration = SignedDuration::from_secs(5);

/// TTL used in synthesised DNS responses for device resolutions.
///
/// Keeps downstream resolver caches short-lived so mapping changes propagate quickly.
const DNS_TTL: u32 = 1;

/// Answers queries for `<slug>.firezone.network`, and PTR queries in `firezone.network`,
/// from the portal.
///
/// Every client may resolve every device in its account; whether it may reach the
/// device is decided on the first packet, see `RequestDeviceAccess`.
#[derive(Default)]
pub struct DeviceStubResolver {
    resolved: HashMap<DomainName, (Ipv4Addr, Ipv6Addr), FastRandomState>,
    pending: ExpiringMap<PortalQuery, SmallVec<[PendingQuery; 2]>>,

    events: VecDeque<Event>,
}

/// A question for the portal, shared by every DNS query waiting on its answer.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum PortalQuery {
    Resolve(DomainName),
    Browse(DomainName),
}

pub(crate) enum ResolveStrategy {
    /// The query is not for a device name.
    Passthrough,
    /// The query is for a device name and a response has been formed.
    LocalResponse(dns_types::Response),
    /// The query is for a device name but we cannot answer it yet.
    Pending,
}

#[derive(Debug)]
pub(crate) enum Event {
    QueryDomain {
        domain: DomainName,
    },
    BrowseDomain {
        domain: DomainName,
    },
    SendResponse {
        local: SocketAddr,
        remote: SocketAddr,
        transport: dns::Transport,
        response: dns_types::Response,
    },
}

#[derive(Debug)]
struct PendingQuery {
    local: SocketAddr,
    remote: SocketAddr,
    transport: dns::Transport,
    query: dns_types::Query,
}

impl DeviceStubResolver {
    /// Processes a DNS query against the device domain.
    pub(crate) fn handle_query(
        &mut self,
        query: &dns_types::Query,
        local: SocketAddr,
        remote: SocketAddr,
        transport: dns::Transport,
        now: Timestamp,
    ) -> ResolveStrategy {
        let domain = query.domain();
        let qtype = query.qtype();

        if qtype == dns_types::RecordType::PTR && is_in_device_domain(&domain) {
            return self.ask_portal(
                PortalQuery::Browse(domain),
                query,
                local,
                remote,
                transport,
                now,
            );
        }

        if device_slug(&domain).is_none() {
            return ResolveStrategy::Passthrough;
        }

        // Only A and AAAA are answered from device resolutions; for any other
        // qtype, the name exists but we have no records of that type (NOERROR + empty).
        if qtype != dns_types::RecordType::A && qtype != dns_types::RecordType::AAAA {
            return ResolveStrategy::LocalResponse(
                dns_types::ResponseBuilder::for_query(query, dns_types::ResponseCode::NOERROR)
                    .build(),
            );
        }

        if let Some((ipv4, ipv6)) = self.resolved.get(&domain) {
            return ResolveStrategy::LocalResponse(build_response(
                query,
                domain.clone(),
                *ipv4,
                *ipv6,
            ));
        }

        self.ask_portal(
            PortalQuery::Resolve(domain),
            query,
            local,
            remote,
            transport,
            now,
        )
    }

    pub(crate) fn handle_device_domain_resolved(
        &mut self,
        domain: DomainName,
        result: Result<(Ipv4Addr, Ipv6Addr), FailReason>,
    ) {
        let Some(pending) = self.pending.remove(&PortalQuery::Resolve(domain.clone())) else {
            tracing::debug!(%domain, "Received device resolution for unknown query");
            return;
        };

        tracing::debug!(%domain, ?result, "Device name resolved");

        if let Ok((ipv4, ipv6)) = result {
            self.resolved.insert(domain, (ipv4, ipv6));
        }

        self.respond(pending.value, |query| match &result {
            Ok((ipv4, ipv6)) => build_response(query, query.domain(), *ipv4, *ipv6),
            Err(reason) => failure_response(query, reason),
        });
    }

    /// Answers the PTR queries for `domain` with the names the portal listed, the TTL, in
    /// seconds, it gave them and how many names there are in all.
    ///
    /// The answer keeps as many of the names as fit in a DNS message and notes how many
    /// it lists if that is fewer than all of them.
    pub(crate) fn handle_device_domain_browsed(
        &mut self,
        domain: DomainName,
        result: Result<(Vec<DomainName>, u32, usize), FailReason>,
    ) {
        let Some(pending) = self.pending.remove(&PortalQuery::Browse(domain.clone())) else {
            tracing::debug!(%domain, "Received device domain listing for unknown query");
            return;
        };

        tracing::debug!(%domain, ?result, "Device domain browsed");

        self.respond(pending.value, |query| match &result {
            Ok((names, ttl, total)) => {
                let records = names
                    .iter()
                    .map(|name| (query.domain(), *ttl, dns_types::records::ptr(name.clone())));

                let (builder, listed) =
                    dns_types::ResponseBuilder::for_query(query, dns_types::ResponseCode::NOERROR)
                        .with_records_that_fit(records);
                let note = (listed < *total).then(|| format!("Lists {listed} of {total} names"));

                builder.with_note(note).build()
            }
            Err(reason) => failure_response(query, reason),
        });
    }

    /// Forgets the resolution of a device, so its next lookup asks the portal again.
    ///
    /// A resolution stands for the grant that came with it; when the grant goes, so
    /// does the answer.
    pub(crate) fn poll_event(&mut self) -> Option<Event> {
        self.events.pop_front()
    }

    pub(crate) fn handle_timeout(&mut self, now: Timestamp) {
        self.pending.handle_timeout(now);
        while let Some(expiring_map::Event::EntryExpired {
            key: question,
            value: waiters,
        }) = self.pending.poll_event()
        {
            tracing::debug!(
                ?question,
                "Pending device DNS query timed out; returning SERVFAIL"
            );

            self.respond(waiters, dns_types::Response::servfail);
        }
    }

    pub(crate) fn poll_timeout(&self) -> Option<Timestamp> {
        self.pending.poll_timeout()
    }

    fn ask_portal(
        &mut self,
        question: PortalQuery,
        query: &dns_types::Query,
        local: SocketAddr,
        remote: SocketAddr,
        transport: dns::Transport,
        now: Timestamp,
    ) -> ResolveStrategy {
        let pending = PendingQuery {
            local,
            remote,
            transport,
            query: query.clone(),
        };

        if let Some(waiters) = self.pending.get_mut(&question) {
            waiters.push(pending);

            return ResolveStrategy::Pending;
        }

        self.pending
            .insert(question.clone(), smallvec![pending], now, QUERY_TIMEOUT);

        tracing::debug!(?question, "Asking portal");

        self.events.push_back(match question {
            PortalQuery::Resolve(domain) => Event::QueryDomain { domain },
            PortalQuery::Browse(domain) => Event::BrowseDomain { domain },
        });

        ResolveStrategy::Pending
    }

    fn respond(
        &mut self,
        waiters: SmallVec<[PendingQuery; 2]>,
        response: impl Fn(&dns_types::Query) -> dns_types::Response,
    ) {
        for pending in waiters {
            self.events.push_back(Event::SendResponse {
                response: response(&pending.query),
                local: pending.local,
                remote: pending.remote,
                transport: pending.transport,
            });
        }
    }
}

fn build_response(
    query: &dns_types::Query,
    domain: dns_types::DomainName,
    ipv4: Ipv4Addr,
    ipv6: Ipv6Addr,
) -> dns_types::Response {
    let builder = dns_types::ResponseBuilder::for_query(query, dns_types::ResponseCode::NOERROR);

    match query.qtype() {
        dns_types::RecordType::A => builder
            .with_records(iter::once((domain, DNS_TTL, dns_types::records::a(ipv4))))
            .build(),
        dns_types::RecordType::AAAA => builder
            .with_records(iter::once((
                domain,
                DNS_TTL,
                dns_types::records::aaaa(ipv6),
            )))
            .build(),
        // The name exists but we don't have a record of the requested type.
        _ => builder.build(),
    }
}

fn failure_response(query: &dns_types::Query, reason: &FailReason) -> dns_types::Response {
    match reason {
        FailReason::NotFound => dns_types::Response::nxdomain(query),
        // The name exists but holds no records of the queried type.
        FailReason::NotADevice => dns_types::Response::no_error(query),
        FailReason::Offline
        | FailReason::VersionMismatch
        | FailReason::Forbidden
        | FailReason::Disabled
        | FailReason::AmbiguousAddress
        | FailReason::MissingAddress
        | FailReason::InvalidAddress
        | FailReason::Unknown => dns_types::Response::servfail(query),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::IpAddr;

    const LOCAL: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 53);
    const REMOTE: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 12345);
    const DEVICE: &str = "laptop.firezone.network";
    const TEST_IPV4: Ipv4Addr = Ipv4Addr::new(100, 64, 0, 42);
    const TEST_IPV6: Ipv6Addr = Ipv6Addr::new(0xfd00, 0x2021, 0x1111, 0, 0, 0, 0, 42);

    #[test]
    fn passes_through_names_outside_the_device_domain() {
        let mut resolver = DeviceStubResolver::default();

        for domain in [
            "other.example.com",
            "firezone.network",
            "a.b.firezone.network",
            "laptop.firezone.network.example.com",
        ] {
            let s = handle(&mut resolver, domain, dns_types::RecordType::A);

            assert!(matches!(s, ResolveStrategy::Passthrough), "{domain}");
        }

        assert!(resolver.poll_event().is_none());
    }

    #[test]
    fn answers_unsupported_qtypes_with_empty_noerror() {
        let mut resolver = DeviceStubResolver::default();

        let ResolveStrategy::LocalResponse(resp) =
            handle(&mut resolver, DEVICE, dns_types::RecordType::TXT)
        else {
            panic!("expected LocalResponse")
        };

        assert_eq!(resp.response_code(), dns_types::ResponseCode::NOERROR);
        assert_eq!(resp.records().count(), 0);
        assert!(resolver.poll_event().is_none());
    }

    #[test]
    fn queries_the_portal_once_for_a_and_aaaa() {
        let mut resolver = DeviceStubResolver::default();

        assert!(matches!(
            handle(&mut resolver, DEVICE, dns_types::RecordType::A),
            ResolveStrategy::Pending
        ));
        assert!(matches!(
            handle(&mut resolver, DEVICE, dns_types::RecordType::AAAA),
            ResolveStrategy::Pending
        ));

        let Some(Event::QueryDomain { domain }) = resolver.poll_event() else {
            panic!("expected QueryDomain event")
        };
        assert_eq!(domain.to_string(), DEVICE);
        assert!(resolver.poll_event().is_none());
    }

    #[test]
    fn resolution_answers_every_waiter() {
        let mut resolver = DeviceStubResolver::default();
        handle(&mut resolver, DEVICE, dns_types::RecordType::A);
        handle(&mut resolver, DEVICE, dns_types::RecordType::AAAA);
        let remote = SocketAddr::new(REMOTE.ip(), REMOTE.port() + 1);
        resolver.handle_query(
            &query(DEVICE, dns_types::RecordType::A).with_id(42),
            LOCAL,
            remote,
            dns::Transport::Tcp,
            Timestamp::constant(1_700_000_000, 0),
        );
        drain(&mut resolver);

        resolver.handle_device_domain_resolved(domain(DEVICE), Ok((TEST_IPV4, TEST_IPV6)));

        let events = drain(&mut resolver);
        assert_eq!(events.len(), 3);
        for event in events {
            let Event::SendResponse {
                remote: response_remote,
                transport,
                response,
                ..
            } = event
            else {
                panic!("unexpected event: {event:?}")
            };
            match transport {
                dns::Transport::Tcp => {
                    assert_eq!(response_remote, remote);
                    assert_eq!(response.id(), 42);
                }
                dns::Transport::Udp => assert_eq!(response_remote, REMOTE),
            }
            let expected = match response.qtype() {
                dns_types::RecordType::A => dns_types::records::a(TEST_IPV4),
                dns_types::RecordType::AAAA => dns_types::records::aaaa(TEST_IPV6),
                qtype => panic!("unexpected record type: {qtype}"),
            };
            assert!(response.records().any(|r| r.data() == &expected));
        }
    }

    #[test]
    fn serves_repeat_queries_from_the_cache() {
        let mut resolver = DeviceStubResolver::default();
        handle(&mut resolver, DEVICE, dns_types::RecordType::A);
        drain(&mut resolver);
        resolver.handle_device_domain_resolved(domain(DEVICE), Ok((TEST_IPV4, TEST_IPV6)));
        drain(&mut resolver);

        let ResolveStrategy::LocalResponse(resp) =
            handle(&mut resolver, DEVICE, dns_types::RecordType::AAAA)
        else {
            panic!("expected LocalResponse")
        };

        assert!(
            resp.records()
                .any(|r| r.data() == &dns_types::records::aaaa(TEST_IPV6))
        );
        assert!(resolver.poll_event().is_none());
    }

    #[test]
    fn not_found_is_nxdomain_and_other_failures_are_servfail() {
        for (reason, code) in [
            (FailReason::NotFound, dns_types::ResponseCode::NXDOMAIN),
            (FailReason::Offline, dns_types::ResponseCode::SERVFAIL),
        ] {
            let mut resolver = DeviceStubResolver::default();
            handle(&mut resolver, DEVICE, dns_types::RecordType::A);
            drain(&mut resolver);

            resolver.handle_device_domain_resolved(domain(DEVICE), Err(reason));

            let events = drain(&mut resolver);
            let [Event::SendResponse { response, .. }] = events.as_slice() else {
                panic!("unexpected events: {events:?}")
            };
            assert_eq!(response.response_code(), code);
        }
    }

    #[test]
    fn pending_query_times_out_with_servfail() {
        let mut resolver = DeviceStubResolver::default();
        let now = Timestamp::constant(1_700_000_000, 0);
        resolver.handle_query(
            &query(DEVICE, dns_types::RecordType::A),
            LOCAL,
            REMOTE,
            dns::Transport::Udp,
            now,
        );
        resolver.handle_query(
            &query(DEVICE, dns_types::RecordType::A).with_id(42),
            LOCAL,
            REMOTE,
            dns::Transport::Udp,
            now + SignedDuration::from_secs(1),
        );
        drain(&mut resolver);

        resolver.handle_timeout(now + QUERY_TIMEOUT);

        let events = drain(&mut resolver);
        assert_eq!(events.len(), 2);
        for event in events {
            let Event::SendResponse { response, .. } = event else {
                panic!("unexpected event: {event:?}")
            };
            assert_eq!(response.response_code(), dns_types::ResponseCode::SERVFAIL);
        }

        resolver.handle_device_domain_resolved(domain(DEVICE), Ok((TEST_IPV4, TEST_IPV6)));

        assert!(resolver.poll_event().is_none());
    }

    #[test]
    fn asks_the_portal_once_for_ptr_queries_in_the_device_domain() {
        let mut resolver = DeviceStubResolver::default();

        for domain in ["firezone.network", DEVICE, "a.b.firezone.network", DEVICE] {
            let s = handle(&mut resolver, domain, dns_types::RecordType::PTR);

            assert!(matches!(s, ResolveStrategy::Pending), "{domain}");
        }
        let s = handle(&mut resolver, "example.com", dns_types::RecordType::PTR);
        assert!(matches!(s, ResolveStrategy::Passthrough));

        let browsed = drain(&mut resolver)
            .into_iter()
            .map(|event| {
                let Event::BrowseDomain { domain } = event else {
                    panic!("unexpected event: {event:?}")
                };

                domain.to_string()
            })
            .collect::<Vec<_>>();
        assert_eq!(
            browsed,
            ["firezone.network", DEVICE, "a.b.firezone.network"]
        );
    }

    #[test]
    fn answers_ptr_queries_with_the_listed_names_for_the_portal_ttl() {
        let mut resolver = DeviceStubResolver::default();
        handle(
            &mut resolver,
            "firezone.network",
            dns_types::RecordType::PTR,
        );
        drain(&mut resolver);

        resolver.handle_device_domain_browsed(
            domain("firezone.network"),
            Ok((vec![domain("your-devices.firezone.network")], 30, 1)),
        );

        let events = drain(&mut resolver);
        let [Event::SendResponse { response, .. }] = events.as_slice() else {
            panic!("unexpected events: {events:?}")
        };
        let expected = dns_types::records::ptr(domain("your-devices.firezone.network"));
        assert_eq!(response.response_code(), dns_types::ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 1);
        assert!(
            response
                .records()
                .all(|r| r.data() == &expected && r.ttl().as_secs() == 30)
        );
    }

    #[test]
    fn lists_the_first_names_that_fit_in_a_message_and_notes_how_many() {
        let mut resolver = DeviceStubResolver::default();
        resolver.handle_query(
            &query("all-devices.firezone.network", dns_types::RecordType::PTR).with_edns(),
            LOCAL,
            REMOTE,
            dns::Transport::Tcp,
            Timestamp::constant(1_700_000_000, 0),
        );
        drain(&mut resolver);
        let names = (0..2_000)
            .map(|n| domain(&format!("{}-{n}.firezone.network", "a".repeat(40))))
            .collect::<Vec<_>>();

        resolver.handle_device_domain_browsed(
            domain("all-devices.firezone.network"),
            Ok((names.clone(), 30, 3_000)),
        );

        let events = drain(&mut resolver);
        let [Event::SendResponse { response, .. }] = events.as_slice() else {
            panic!("unexpected events: {events:?}")
        };
        let bytes = response.clone().into_bytes(u16::MAX);
        let response = dns_types::Response::parse(&bytes).unwrap();
        let listed = response.records().count();
        assert!(!response.truncated());
        assert!(bytes.len() > 65_000, "the listing fills the message");
        assert!(
            response
                .records()
                .zip(&names)
                .all(|(r, name)| r.data() == &dns_types::records::ptr(name.clone()))
        );
        assert_eq!(
            response.note(),
            Some(format!("Lists {listed} of 3000 names").as_str())
        );
    }

    #[test]
    fn a_name_that_is_not_a_device_has_no_addresses() {
        let mut resolver = DeviceStubResolver::default();
        handle(&mut resolver, DEVICE, dns_types::RecordType::A);
        drain(&mut resolver);

        resolver.handle_device_domain_resolved(domain(DEVICE), Err(FailReason::NotADevice));

        let events = drain(&mut resolver);
        let [Event::SendResponse { response, .. }] = events.as_slice() else {
            panic!("unexpected events: {events:?}")
        };
        assert_eq!(response.response_code(), dns_types::ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    fn handle(
        resolver: &mut DeviceStubResolver,
        domain: &str,
        record_type: dns_types::RecordType,
    ) -> ResolveStrategy {
        resolver.handle_query(
            &query(domain, record_type),
            LOCAL,
            REMOTE,
            dns::Transport::Udp,
            Timestamp::constant(1_700_000_000, 0),
        )
    }

    fn drain(resolver: &mut DeviceStubResolver) -> Vec<Event> {
        iter::from_fn(|| resolver.poll_event()).collect()
    }

    fn domain(domain: &str) -> DomainName {
        domain.parse().unwrap()
    }

    fn query(domain: &str, record_type: dns_types::RecordType) -> dns_types::Query {
        dns_types::Query::new(domain.parse().unwrap(), record_type)
    }
}
