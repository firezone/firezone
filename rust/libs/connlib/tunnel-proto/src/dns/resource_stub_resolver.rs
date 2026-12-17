use std::{
    cmp::Ordering,
    collections::{BTreeSet, HashMap, VecDeque, hash_map::Entry},
    hash::{Hash, Hasher},
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::Arc,
};

use connlib_model::{IpStack, ResourceId};
use dns_types::{
    DomainName, DomainNameRef, OwnedRecordData, Query, RecordType, Response, ResponseBuilder,
    ResponseCode,
};
use fast_random_state::FastRandomState;
use itertools::Itertools as _;
use jiff::{SignedDuration, Timestamp};
use logging::err_with_src;
use opentelemetry::metrics::Histogram;

use crate::{
    client::IpProvider,
    dns::pattern::{Candidate, MatchKind, Pattern},
    otel,
    p2p_control::dns_resource_nat::ProxyIps,
};

/// The DNS over HTTPS canary domain used by Firefox to check whether DoH can be enabled by default.
///
/// Responding to queries for this domain with NXDOMAIN will disable DoH.
/// See <https://support.mozilla.org/en-US/kb/canary-domain-use-application-dnsnet>.
/// For Chrome and other Chrome-based browsers, this is not required as
/// Chrome will automatically disable DoH if your server(s) don't support
/// it. See <https://www.chromium.org/developers/dns-over-https/#faq>.
///
/// SAFETY: We have a unit-test for it.
pub const DOH_CANARY_DOMAIN: DomainNameRef =
    unsafe { DomainNameRef::from_octets_unchecked(b"\x13use-application-dns\x03net\x00") };

/// The canary domains used by iCloud Private Relay to check whether it may be used on a network.
///
/// Responding to queries for these domains with NXDOMAIN disables Private Relay,
/// which would otherwise resolve names for Safari without going through us.
/// See <https://developer.apple.com/support/prepare-your-network-for-icloud-private-relay>.
///
/// SAFETY: We have a unit-test for it.
const PRIVATE_RELAY_CANARY_DOMAINS: [DomainNameRef; 2] = unsafe {
    [
        DomainNameRef::from_octets_unchecked(b"\x04mask\x06icloud\x03com\x00"),
        DomainNameRef::from_octets_unchecked(b"\x07mask-h2\x06icloud\x03com\x00"),
    ]
};

/// The zone used for Discovery of Designated Resolvers (DDR).
///
/// Forwarding `_dns.resolver.arpa` upstream lets the OS discover the upstream's
/// encrypted resolvers and send queries straight to them, bypassing us.
/// We have no designated resolvers, which is signalled by answering NODATA.
/// See <https://www.rfc-editor.org/rfc/rfc9462#section-4>.
///
/// SAFETY: We have a unit-test for it.
const DDR_ZONE: DomainNameRef =
    unsafe { DomainNameRef::from_octets_unchecked(b"\x08resolver\x04arpa\x00") };

const DNS_TTL: u32 = 1;
const REVERSE_DNS_ADDRESS_END: &str = "arpa";
const REVERSE_DNS_ADDRESS_V4: &str = "in-addr";
const REVERSE_DNS_ADDRESS_V6: &str = "ip6";

pub struct ResourceStubResolver {
    fqdn_to_ips: HashMap<
        dns_types::DomainName,
        (
            DnsResourceDomain,
            ProxyIps,
            BTreeSet<(Pattern, ResourceId)>,
            Timestamp,
        ),
        FastRandomState,
    >,
    /// How many entries of `fqdn_to_ips` are assigned to each pattern and resource.
    assignment_counts: HashMap<(Pattern, ResourceId), u64>,
    /// Only ever advanced so that an id is never reused for a different domain.
    next_domain_id: DnsResourceDomainId,
    ips_to_fqdn: HashMap<IpAddr, dns_types::DomainName>,
    ip_provider: IpProvider,
    /// All DNS resources we know about, sorted by their glob pattern.
    dns_resources: BTreeSet<Resource>,
    search_domain: Option<DomainName>,

    events: VecDeque<Event>,

    record_age: Histogram<f64>,
    record_count: Histogram<u64>,
}

/// A domain that the [`ResourceStubResolver`] has resolved for a DNS resource.
///
/// The resolver creates exactly one per name and never reuses an id,
/// so equality, ordering and hashing only consider the id.
#[derive(Clone, derive_more::Display, derive_more::Debug)]
#[display("{name}")]
#[debug("{name} (#{})", id.0)]
pub(crate) struct DnsResourceDomain {
    id: DnsResourceDomainId,
    name: Arc<DomainName>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub(crate) struct DnsResourceDomainId(u64);

impl DnsResourceDomainId {
    /// Returns this id and advances `self` to the next one.
    fn take(&mut self) -> Self {
        let id = *self;
        self.0 += 1;

        id
    }
}

impl DnsResourceDomain {
    pub(crate) fn name(&self) -> &DomainName {
        &self.name
    }

    pub(crate) fn id(&self) -> DnsResourceDomainId {
        self.id
    }

    #[cfg(test)]
    pub(crate) fn for_test(id: u64, name: DomainName) -> Self {
        Self {
            id: DnsResourceDomainId(id),
            name: Arc::new(name),
        }
    }
}

impl PartialEq for DnsResourceDomain {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

impl Eq for DnsResourceDomain {}

impl Hash for DnsResourceDomain {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.id.hash(state);
    }
}

impl PartialOrd for DnsResourceDomain {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for DnsResourceDomain {
    fn cmp(&self, other: &Self) -> Ordering {
        self.id.cmp(&other.id)
    }
}

/// Tells the Client how to reply to a single DNS query
#[derive(Debug)]
pub(crate) enum ResolveStrategy {
    /// The query is for a Resource and can be answered instantly.
    LocalResponse {
        response: Response,
        routes: Vec<DnsResourceRoute>,
    },
    /// The query is for a non-Resource, forward it locally to an upstream or system resolver.
    RecurseLocal,
    /// The query is for a DNS resource but for a type that we don't intercept (i.e. SRV, TXT, ...), forward it to the site that hosts the DNS resource and resolve it there.
    RecurseSite(Vec<ResourceId>),
}

/// Describes the record used to answer a query for a DNS resource.
#[derive(Debug, Clone, Copy, PartialEq)]
struct RecordStats {
    age: SignedDuration,
    /// How many records are assigned to the matched resource.
    count: u64,
    match_kind: MatchKind,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Resource {
    pattern: Pattern,
    id: ResourceId,
    ip_stack: IpStack,
}

#[derive(Default)]
pub(crate) struct AddResourceResult {
    pub is_new: bool,
    pub routes: Vec<DnsResourceRoute>,
}

#[derive(Debug)]
pub(crate) struct DnsResourceRoute {
    pub domain: DnsResourceDomain,
    pub pattern: Pattern,
    pub resource_id: ResourceId,
    pub proxy_ips: ProxyIps,
}

impl Default for ResourceStubResolver {
    fn default() -> Self {
        ResourceStubResolver::new(Default::default())
    }
}

impl ResourceStubResolver {
    pub(crate) fn new(records: BTreeSet<DnsResourceRecord>) -> Self {
        let mut ips_to_fqdn = HashMap::default();
        let mut fqdn_to_ips = HashMap::default();
        let mut assignment_counts = HashMap::<_, u64>::default();
        let mut next_domain_id = DnsResourceDomainId::default();
        let mut ip_provider = IpProvider::for_resources();

        if !records.is_empty() {
            tracing::info!(count = %records.len(), "Re-seeding records for DNS resources");

            // Advance IP provider to make sure future addresses are unique.
            for _ in &records {
                let _ = ip_provider.get_proxy_ips();
            }

            for record in records {
                let ips = record.ips;

                for ip in ips.iter() {
                    ips_to_fqdn.insert(ip, record.domain.clone());
                }

                let domain = DnsResourceDomain {
                    id: next_domain_id.take(),
                    name: Arc::new(record.domain.clone()),
                };

                for assignment in &record.resources {
                    *assignment_counts.entry(assignment.clone()).or_default() += 1;
                }

                fqdn_to_ips.insert(
                    record.domain,
                    (domain, ips, record.resources, record.created_at),
                );
            }
        }

        ResourceStubResolver {
            fqdn_to_ips,
            assignment_counts,
            next_domain_id,
            ips_to_fqdn,
            ip_provider,
            dns_resources: Default::default(),
            search_domain: Default::default(),
            events: Default::default(),
            record_age: otel_instruments::dns_resource_record_age(),
            record_count: otel_instruments::dns_resource_record_count(),
        }
    }

    pub(crate) fn resolved_resources(
        &self,
    ) -> impl Iterator<Item = (&DnsResourceDomain, &ResourceId, ProxyIps)> + '_ {
        self.fqdn_to_ips
            .values()
            .flat_map(move |(domain, ips, resources, _)| {
                resources.iter().filter_map(move |(pattern, rid)| {
                    let ips = self.ips_for_resource(ips, pattern, rid)?;

                    Some((domain, rid, ips))
                })
            })
    }

    pub(crate) fn resolved_domain(&self, name: &DomainName) -> Option<DnsResourceDomain> {
        let (domain, _, _, _) = self.fqdn_to_ips.get(name)?;

        Some(domain.clone())
    }

    fn ips_for_resource(
        &self,
        ips: &ProxyIps,
        pattern: &Pattern,
        rid: &ResourceId,
    ) -> Option<ProxyIps> {
        let resource = self
            .dns_resources
            .iter()
            .find(|resource| resource.id == *rid && &resource.pattern == pattern)?;

        Some(ips.for_stack(resource.ip_stack))
    }

    pub(crate) fn add_resource(
        &mut self,
        id: ResourceId,
        pattern: String,
        ip_stack: IpStack,
    ) -> AddResourceResult {
        let parsed_pattern = match Pattern::new(&pattern) {
            Ok(p) => p,
            Err(e) => {
                tracing::warn!(%pattern, "Domain pattern is not valid: {}", err_with_src(&e));
                return AddResourceResult::default();
            }
        };

        let resource = Resource {
            pattern: parsed_pattern,
            id,
            ip_stack,
        };
        let is_new = !self.dns_resources.contains(&resource);

        self.dns_resources.retain(|resource| resource.id != id);
        self.dns_resources.insert(resource.clone());

        let mut records_changed = false;
        for (_, _, resources, _) in self.fqdn_to_ips.values_mut() {
            for assignment in resources.extract_if(.., |(pattern, rid)| {
                *rid == id && pattern != &resource.pattern
            }) {
                if let Entry::Occupied(mut count) = self.assignment_counts.entry(assignment) {
                    *count.get_mut() -= 1;

                    if *count.get() == 0 {
                        count.remove();
                    }
                }

                records_changed = true;
            }
        }

        let assignment = (resource.pattern.clone(), resource.id);
        let routes = if is_new {
            self.fqdn_to_ips
                .values()
                .filter(|(_, _, resources, _)| resources.contains(&assignment))
                .map(|(domain, ips, _, _)| DnsResourceRoute {
                    domain: domain.clone(),
                    pattern: resource.pattern.clone(),
                    resource_id: resource.id,
                    proxy_ips: ips.for_stack(resource.ip_stack),
                })
                .collect()
        } else {
            Vec::new()
        };

        if records_changed {
            self.events.push_back(Event::RecordsChanged(self.records()));
        }

        AddResourceResult { is_new, routes }
    }

    pub(crate) fn remove_resource(&mut self, id: ResourceId) {
        for r in self.dns_resources.extract_if(.., |r| r.id == id) {
            drop(r)
        }
    }

    fn get_or_assign_a_records(
        &mut self,
        fqdn: dns_types::DomainName,
        resources: Vec<Resource>,
        now: Timestamp,
    ) -> (Vec<OwnedRecordData>, Vec<DnsResourceRoute>) {
        let has_ipv4_resource = resources
            .iter()
            .any(|resource| resource.ip_stack.supports_ipv4());

        let (ips, routes) = self.get_or_assign_ips(fqdn, resources, now);
        let records = ips
            .into_iter()
            .filter_map(get_v4)
            .filter(|_| has_ipv4_resource)
            .map(dns_types::records::a)
            .collect_vec();

        (records, routes)
    }

    fn get_or_assign_aaaa_records(
        &mut self,
        fqdn: dns_types::DomainName,
        resources: Vec<Resource>,
        now: Timestamp,
    ) -> (Vec<OwnedRecordData>, Vec<DnsResourceRoute>) {
        let has_ipv6_resource = resources
            .iter()
            .any(|resource| resource.ip_stack.supports_ipv6());

        let (ips, routes) = self.get_or_assign_ips(fqdn, resources, now);
        let records = ips
            .into_iter()
            .filter_map(get_v6)
            .filter(|_| has_ipv6_resource)
            .map(dns_types::records::aaaa)
            .collect_vec();

        (records, routes)
    }

    fn get_or_assign_ips(
        &mut self,
        fqdn: dns_types::DomainName,
        resources: Vec<Resource>,
        now: Timestamp,
    ) -> (Vec<IpAddr>, Vec<DnsResourceRoute>) {
        let mut records_changed = false;

        let (domain, ips, assigned_resources, _) = match self.fqdn_to_ips.entry(fqdn.clone()) {
            Entry::Occupied(o) => o.into_mut(),
            Entry::Vacant(v) => {
                let Some(ips) = self.ip_provider.get_proxy_ips() else {
                    return (Vec::new(), Vec::new());
                };

                let domain = DnsResourceDomain {
                    id: self.next_domain_id.take(),
                    name: Arc::new(fqdn.clone()),
                };

                tracing::debug!(domain = %fqdn, ?ips, "Assigning proxy IPs");

                records_changed = true;

                v.insert((domain, ips, BTreeSet::default(), now))
            }
        };
        for ip in ips.iter() {
            self.ips_to_fqdn.insert(ip, fqdn.clone());
        }
        let routes = resources
            .into_iter()
            .filter_map(|resource| {
                let is_new = assigned_resources.insert((resource.pattern.clone(), resource.id));
                records_changed |= is_new;

                if is_new {
                    *self
                        .assignment_counts
                        .entry((resource.pattern.clone(), resource.id))
                        .or_default() += 1;
                }

                is_new.then(|| DnsResourceRoute {
                    domain: domain.clone(),
                    pattern: resource.pattern,
                    resource_id: resource.id,
                    proxy_ips: ips.for_stack(resource.ip_stack),
                })
            })
            .collect();

        let ips = ips.iter().collect();

        if records_changed {
            self.events.push_back(Event::RecordsChanged(self.records()));
        };

        (ips, routes)
    }

    /// Attempts to match the given domain against our list of possible patterns.
    ///
    /// This performs a linear search and is thus O(N) and **must not** be called in the hot-path of packet routing.
    fn match_resource_linear(&self, domain: &dns_types::DomainName) -> Vec<Resource> {
        let name = Candidate::from_domain(domain);

        let mut matches = Vec::default();

        for r in &self.dns_resources {
            if r.pattern.matches(&name) {
                tracing::trace!(id = %r.id, pattern = %r.pattern, %domain, "Matched resource");

                matches.push(r.clone());
            }
        }

        if matches.is_empty() && tracing::enabled!(tracing::Level::TRACE) {
            let patterns = self.dns_resources.iter().map(|r| &r.pattern).join(" | ");
            let patterns = format!("[{patterns}]");

            tracing::trace!(%domain, %patterns, "No resources matched");
        }

        matches
    }

    fn resource_address_name_by_reservse_dns(
        &self,
        reverse_dns_name: &dns_types::DomainName,
    ) -> Option<dns_types::DomainName> {
        let address = reverse_dns_addr(&reverse_dns_name.to_string())?;
        let domain = self.ips_to_fqdn.get(&address)?;

        Some(domain.clone())
    }

    /// Processes the incoming DNS query.
    pub(crate) fn handle_query(&mut self, query: &Query, now: Timestamp) -> ResolveStrategy {
        let domain = query.domain();
        let qtype = query.qtype();

        tracing::trace!("Parsed packet as DNS query: '{qtype} {domain}'");

        if domain == DOH_CANARY_DOMAIN || PRIVATE_RELAY_CANARY_DOMAINS.iter().any(|c| domain == *c)
        {
            return ResolveStrategy::LocalResponse {
                response: Response::nxdomain(query),
                routes: Vec::new(),
            };
        }

        if domain.ends_with(&DDR_ZONE) {
            return ResolveStrategy::LocalResponse {
                response: Response::no_error(query),
                routes: Vec::new(),
            };
        }

        // `match_resource` is `O(N)` which we deem fine for DNS queries.
        let maybe_resource = self.match_resource_linear(&domain);
        let matched = maybe_resource
            .iter()
            .min_by(|r1, r2| r1.pattern.cmp(&r2.pattern).then_with(|| r2.id.cmp(&r1.id)))
            .map(|r| (r.pattern.clone(), r.id));

        let (records, routes) = match (qtype, maybe_resource) {
            (RecordType::A, resources) if !resources.is_empty() => {
                self.get_or_assign_a_records(domain.clone(), resources, now)
            }
            (RecordType::AAAA, resources) if !resources.is_empty() => {
                self.get_or_assign_aaaa_records(domain.clone(), resources, now)
            }
            (RecordType::SRV | RecordType::TXT, resources) => {
                let resource_ids = resources
                    .iter()
                    .sorted_by(|r1, r2| r1.pattern.cmp(&r2.pattern).then_with(|| r2.id.cmp(&r1.id)))
                    .map(|resource| resource.id)
                    .collect_vec();
                if resource_ids.is_empty() {
                    return ResolveStrategy::RecurseLocal;
                }

                tracing::debug!(%qtype, ?resource_ids, "Forwarding query for DNS resource to corresponding site");

                return ResolveStrategy::RecurseSite(resource_ids);
            }
            (RecordType::PTR, _) => {
                let Some(fqdn) = self.resource_address_name_by_reservse_dns(&domain) else {
                    return ResolveStrategy::RecurseLocal;
                };

                (vec![dns_types::records::ptr(fqdn)], Vec::new())
            }
            (RecordType::HTTPS, resources) if !resources.is_empty() => {
                // We must intercept queries for the HTTPS record type to force the client to issue an A / AAAA query instead.
                // Otherwise, the client won't use the IPs we issue for a particular domain and the traffic cannot be tunneled.

                self.record_metrics(qtype, &domain, matched, now);

                return ResolveStrategy::LocalResponse {
                    response: Response::no_error(query),
                    routes: Vec::new(),
                };
            }
            _ => return ResolveStrategy::RecurseLocal,
        };

        tracing::trace!(%qtype, %domain, records = ?records, "Forming DNS response");

        let response = ResponseBuilder::for_query(query, ResponseCode::NOERROR)
            .with_records(records.into_iter().map(|r| (domain.clone(), DNS_TTL, r)))
            .build();

        self.record_metrics(qtype, &domain, matched, now);

        ResolveStrategy::LocalResponse { response, routes }
    }

    fn record_metrics(
        &self,
        qtype: RecordType,
        domain: &DomainName,
        matched: Option<(Pattern, ResourceId)>,
        now: Timestamp,
    ) {
        let Some(stats) = self.record_stats(domain, matched, now) else {
            return;
        };

        let attributes = [
            otel::attr::dns_question_type(qtype),
            otel::attr::dns_resource_match(stats.match_kind),
        ];

        self.record_age.record(stats.age.as_secs_f64(), &attributes);
        self.record_count.record(stats.count, &attributes);
    }

    fn record_stats(
        &self,
        domain: &DomainName,
        matched: Option<(Pattern, ResourceId)>,
        now: Timestamp,
    ) -> Option<RecordStats> {
        let (_, _, _, created_at) = self.fqdn_to_ips.get(domain)?;
        let assignment = matched?;

        Some(RecordStats {
            age: now.duration_since(*created_at),
            count: self
                .assignment_counts
                .get(&assignment)
                .copied()
                .unwrap_or(0),
            match_kind: assignment.0.match_kind(),
        })
    }

    pub(crate) fn set_search_domain(&mut self, new_search_domain: Option<DomainName>) {
        if self.search_domain == new_search_domain {
            return;
        }

        tracing::debug!(current = ?self.search_domain, new = ?new_search_domain, "Setting new search-domain");

        self.search_domain = new_search_domain;
    }

    pub fn poll_event(&mut self) -> Option<Event> {
        self.events.pop_front()
    }

    fn records(&self) -> BTreeSet<DnsResourceRecord> {
        self.fqdn_to_ips
            .iter()
            .map(
                |(name, (_, ips, resources, created_at))| DnsResourceRecord {
                    domain: name.clone(),
                    resources: resources.clone(),
                    ips: *ips,
                    created_at: *created_at,
                },
            )
            .collect()
    }
}

#[derive(Debug)]
pub enum Event {
    RecordsChanged(BTreeSet<DnsResourceRecord>),
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct DnsResourceRecord {
    pub domain: DomainName,
    pub resources: BTreeSet<(Pattern, ResourceId)>,
    pub ips: ProxyIps,
    pub created_at: Timestamp,
}

pub(crate) fn reverse_dns_addr(name: &str) -> Option<IpAddr> {
    let mut dns_parts = name.split('.').rev();
    if dns_parts.next()? != REVERSE_DNS_ADDRESS_END {
        return None;
    }

    let ip: IpAddr = match dns_parts.next()? {
        REVERSE_DNS_ADDRESS_V4 => reverse_dns_addr_v4(&mut dns_parts)?.into(),
        REVERSE_DNS_ADDRESS_V6 => reverse_dns_addr_v6(&mut dns_parts)?.into(),
        _ => return None,
    };

    if dns_parts.next().is_some() {
        return None;
    }

    Some(ip)
}

fn reverse_dns_addr_v4<'a>(dns_parts: &mut impl Iterator<Item = &'a str>) -> Option<Ipv4Addr> {
    dns_parts.join(".").parse().ok()
}

fn reverse_dns_addr_v6<'a>(dns_parts: &mut impl Iterator<Item = &'a str>) -> Option<Ipv6Addr> {
    dns_parts
        .chunks(4)
        .into_iter()
        .map(|mut s| s.join(""))
        .join(":")
        .parse()
        .ok()
}

fn get_v4(ip: IpAddr) -> Option<Ipv4Addr> {
    match ip {
        IpAddr::V4(v4) => Some(v4),
        IpAddr::V6(_) => None,
    }
}

fn get_v6(ip: IpAddr) -> Option<Ipv6Addr> {
    match ip {
        IpAddr::V4(_) => None,
        IpAddr::V6(v6) => Some(v6),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::str::FromStr as _;
    use test_case::test_case;

    #[test]
    fn reverse_dns_addr_works_v4() {
        assert_eq!(
            reverse_dns_addr("1.2.3.4.in-addr.arpa"),
            Some(Ipv4Addr::new(4, 3, 2, 1).into())
        );
    }

    #[test]
    fn reverse_dns_v4_addr_extra_number() {
        assert_eq!(reverse_dns_addr("0.1.2.3.4.in-addr.arpa"), None);
    }

    #[test]
    fn reverse_dns_addr_wrong_ending() {
        assert_eq!(reverse_dns_addr("1.2.3.4.in-addr.carpa"), None);
    }

    #[test]
    fn reverse_dns_v4_addr_with_ip6_ending() {
        assert_eq!(reverse_dns_addr("1.2.3.4.ip6.arpa"), None);
    }

    #[test]
    fn reverse_dns_addr_v6() {
        assert_eq!(
            reverse_dns_addr(
                "b.a.9.8.7.6.5.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa"
            ),
            Some("2001:db8::567:89ab".parse().unwrap())
        );
    }

    #[test]
    fn reverse_dns_addr_v6_extra_number() {
        assert_eq!(
            reverse_dns_addr(
                "0.b.a.9.8.7.6.5.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa"
            ),
            None
        );
    }

    #[test]
    fn reverse_dns_addr_v6_ipv4_ending() {
        assert_eq!(
            reverse_dns_addr(
                "b.a.9.8.7.6.5.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.in-addr.arpa"
            ),
            None
        );
    }

    #[test]
    fn pattern_displays_without_slash() {
        let pattern = Pattern::new("**.example.com").unwrap();

        assert_eq!(pattern.to_string(), "**.example.com")
    }

    #[test_case("**.example.com", "example.com"; "double star matches root domain")]
    #[test_case("app.**.example.com", "app.bar.foo.example.com"; "double star matches multiple levels within domain")]
    #[test_case("**.example.com", "foo.example.com"; "double star matches one level")]
    #[test_case("**.example.com", "foo.bar.example.com"; "double star matches two levels")]
    #[test_case("*.example.com", "foo.example.com"; "single star matches one level")]
    #[test_case("*.example.com", "example.com"; "single star matches root domain")]
    #[test_case("foo.*.example.com", "foo.bar.example.com"; "single star matches one domain within domain")]
    #[test_case("app.*.*.example.com", "app.foo.bar.example.com"; "single star can appear on multiple levels")]
    #[test_case("app.f??.example.com", "app.foo.example.com"; "question mark matches one letter")]
    #[test_case("app.example.com", "app.example.com"; "matches literal domain")]
    #[test_case("*?*.example.com", "app.example.com"; "mix of * and ?")]
    #[test_case("app.**.web.**.example.com", "app.web.example.com"; "multiple double star within domain")]
    #[test_case("*.Example.com", "example.com"; "single star matches root domain case-insensitively")]
    #[test_case("*.example.com", "EXAMPLE.com"; "single star matches uppercase root domain")]
    #[test_case("**.Example.com", "foo.EXAMPLE.com"; "double star matches case-insensitively")]

    fn domain_pattern_matches(pattern: &str, domain: &str) {
        let pattern = Pattern::new(pattern).unwrap();
        let candidate = Candidate::from_str(domain).unwrap();

        let matches = pattern.matches(&candidate);

        assert!(matches);
    }

    #[test_case("app.*.example.com", "app.foo.bar.example.com"; "single star does not match two level")]
    #[test_case("app.*com", "app.foo.com"; "single star does not match dot")]
    #[test_case("app?com", "app.com"; "question mark does not match dot")]
    fn domain_pattern_does_not_match(pattern: &str, domain: &str) {
        let pattern = Pattern::new(pattern).unwrap();
        let candidate = Candidate::from_str(domain).unwrap();

        let matches = pattern.matches(&candidate);

        assert!(!matches);
    }

    #[test]
    fn prioritises_non_wildcard_over_wildcard_domain() {
        let mut resolver = ResourceStubResolver::default();
        let wc = ResourceId::from_u128(0);
        let non_wc = ResourceId::from_u128(1);

        resolver.add_resource(wc, "**.example.com".to_owned(), IpStack::Dual);
        resolver.add_resource(non_wc, "foo.example.com".to_owned(), IpStack::Dual);

        let resources = resolver.match_resource_linear(&"foo.example.com".parse().unwrap());

        assert_eq!(resources.len(), 2);
        assert_eq!(resources[0].id, non_wc);
        assert_eq!(resources[1].id, wc);
    }

    #[test]
    fn doh_canary_domain_parses_correctly() {
        assert_eq!(DOH_CANARY_DOMAIN.to_string(), "use-application-dns.net")
    }

    #[test]
    fn query_for_doh_canary_domain_records_nx_domain() {
        let mut resolver = ResourceStubResolver::default();

        let query = Query::new(
            "use-application-dns.net"
                .parse::<dns_types::DomainName>()
                .unwrap(),
            RecordType::A,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NXDOMAIN);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn private_relay_canary_domains_parse_correctly() {
        assert_eq!(
            PRIVATE_RELAY_CANARY_DOMAINS.map(|d| d.to_string()),
            ["mask.icloud.com", "mask-h2.icloud.com"]
        )
    }

    #[test]
    fn query_for_private_relay_canary_domain_records_nx_domain() {
        let mut resolver = ResourceStubResolver::default();

        let query = Query::new(
            "mask.icloud.com".parse::<dns_types::DomainName>().unwrap(),
            RecordType::A,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NXDOMAIN);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn ddr_zone_parses_correctly() {
        assert_eq!(DDR_ZONE.to_string(), "resolver.arpa")
    }

    #[test]
    fn query_for_ddr_zone_yields_empty_set() {
        let mut resolver = ResourceStubResolver::default();

        let query = Query::new(
            "_dns.resolver.arpa"
                .parse::<dns_types::DomainName>()
                .unwrap(),
            RecordType::SVCB,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn a_query_for_ipv6_only_resource_yields_empty_set() {
        let mut resolver = ResourceStubResolver::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Ipv6Only,
        );

        let query = Query::new(
            "example.com".parse::<dns_types::DomainName>().unwrap(),
            RecordType::A,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn aaaa_query_for_ipv4_only_resource_yields_empty_set() {
        let mut resolver = ResourceStubResolver::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Ipv4Only,
        );

        let query = Query::new(
            "example.com".parse::<dns_types::DomainName>().unwrap(),
            RecordType::AAAA,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn ip_stack_can_be_restricted_after_initial_query() {
        let mut resolver = ResourceStubResolver::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Dual,
        );

        let query = Query::new(
            "example.com".parse::<dns_types::DomainName>().unwrap(),
            RecordType::AAAA,
        );

        resolver.handle_query(&query, Timestamp::UNIX_EPOCH);

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Ipv4Only,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn ip_stack_is_honored_from_cached_records() {
        let mut resolver = ResourceStubResolver::new(BTreeSet::from([DnsResourceRecord {
            domain: "example.com".parse().unwrap(),
            resources: BTreeSet::from([(
                Pattern::new("example.com").unwrap(),
                ResourceId::from_u128(1),
            )]),
            ips: ProxyIps::for_test(),
            created_at: Timestamp::UNIX_EPOCH,
        }]));

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Ipv4Only,
        );

        let query = Query::new(
            "example.com".parse::<dns_types::DomainName>().unwrap(),
            RecordType::AAAA,
        );

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };

        assert_eq!(response.response_code(), ResponseCode::NOERROR);
        assert_eq!(response.records().count(), 0);
    }

    #[test]
    fn reconciles_stale_cached_assignment_with_current_resource_address() {
        let domain = "db.example.com".parse::<DomainName>().unwrap();
        let resource_id = ResourceId::from_u128(1);
        let mut resolver = ResourceStubResolver::new(BTreeSet::from([DnsResourceRecord {
            domain: domain.clone(),
            resources: BTreeSet::from([(Pattern::new("db.example.com").unwrap(), resource_id)]),
            ips: ProxyIps::for_test(),
            created_at: Timestamp::UNIX_EPOCH,
        }]));

        resolver.add_resource(resource_id, "other.example.com".to_owned(), IpStack::Dual);

        assert_eq!(resolver.resolved_resources().count(), 0);
        assert_eq!(
            resolver.records(),
            BTreeSet::from([DnsResourceRecord {
                domain,
                resources: BTreeSet::new(),
                ips: ProxyIps::for_test(),
                created_at: Timestamp::UNIX_EPOCH,
            }])
        );
    }

    #[test]
    fn emits_new_records_on_assign() {
        let mut resolver = ResourceStubResolver::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Dual,
        );

        let ResolveStrategy::LocalResponse { .. } = resolver.handle_query(
            &Query::new(
                "example.com".parse::<dns_types::DomainName>().unwrap(),
                RecordType::A,
            ),
            Timestamp::UNIX_EPOCH,
        ) else {
            panic!("Unexpected result")
        };

        let Event::RecordsChanged(records) = resolver.poll_event().unwrap();

        assert_eq!(
            records,
            BTreeSet::from([DnsResourceRecord {
                domain: "example.com".parse::<dns_types::DomainName>().unwrap(),
                resources: BTreeSet::from([(
                    Pattern::new("example.com").unwrap(),
                    ResourceId::from_u128(1),
                )]),
                ips: ProxyIps::for_test(),
                created_at: Timestamp::UNIX_EPOCH,
            }])
        )
    }

    #[test]
    fn tracks_record_age_and_count_per_resource() {
        let mut resolver = ResourceStubResolver::default();
        let rid = ResourceId::from_u128(1);
        let start = Timestamp::UNIX_EPOCH;
        let later = start + SignedDuration::from_secs(10);
        let query = |name: &str| Query::new(name.parse::<DomainName>().unwrap(), RecordType::A);
        let stats = |resolver: &mut ResourceStubResolver, name: &str, now| {
            let ResolveStrategy::LocalResponse { .. } = resolver.handle_query(&query(name), now)
            else {
                panic!("Unexpected result")
            };

            let domain = name.parse::<DomainName>().unwrap();
            let matched = resolver
                .match_resource_linear(&domain)
                .into_iter()
                .min_by(|r1, r2| r1.pattern.cmp(&r2.pattern).then_with(|| r2.id.cmp(&r1.id)))
                .map(|r| (r.pattern, r.id));

            resolver.record_stats(&domain, matched, now).unwrap()
        };

        resolver.add_resource(rid, "*.example.com".to_owned(), IpStack::Dual);

        let a = stats(&mut resolver, "a.example.com", start);
        let b = stats(&mut resolver, "b.example.com", later);
        let a_again = stats(&mut resolver, "a.example.com", later);

        assert_eq!(a.age, SignedDuration::ZERO);
        assert_eq!(a.count, 1);
        assert_eq!(a.match_kind, MatchKind::Wildcard);
        assert_eq!(b.age, SignedDuration::ZERO);
        assert_eq!(b.count, 2);
        assert_eq!(a_again.age, SignedDuration::from_secs(10));
        assert_eq!(a_again.count, 2);

        resolver.add_resource(rid, "a.example.com".to_owned(), IpStack::Dual);

        let a_exact = stats(&mut resolver, "a.example.com", later);

        assert_eq!(a_exact.age, SignedDuration::from_secs(10));
        assert_eq!(a_exact.count, 1);
        assert_eq!(a_exact.match_kind, MatchKind::Exact);
        assert!(
            !resolver
                .assignment_counts
                .contains_key(&(Pattern::new("*.example.com").unwrap(), rid))
        );
    }

    #[test]
    fn repeated_queries_dont_emit_events() {
        let mut resolver = ResourceStubResolver::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Dual,
        );

        let ResolveStrategy::LocalResponse { .. } = resolver.handle_query(
            &Query::new(
                "example.com".parse::<dns_types::DomainName>().unwrap(),
                RecordType::A,
            ),
            Timestamp::UNIX_EPOCH,
        ) else {
            panic!("Unexpected result")
        };

        assert!(resolver.poll_event().is_some());

        let ResolveStrategy::LocalResponse { .. } = resolver.handle_query(
            &Query::new(
                "example.com".parse::<dns_types::DomainName>().unwrap(),
                RecordType::A,
            ),
            Timestamp::UNIX_EPOCH,
        ) else {
            panic!("Unexpected result")
        };

        assert!(resolver.poll_event().is_none());
    }
}

#[cfg(feature = "divan")]
#[allow(clippy::unwrap_used)]
mod benches {
    use super::*;
    use rand::{RngExt, distr::SampleString, seq::IteratorRandom};

    #[divan::bench(
        consts = [10, 100, 1_000, 10_000, 100_000]
    )]
    fn match_domain_linear<const NUM_RES: u128>(bencher: divan::Bencher) {
        bencher
            .with_inputs(|| {
                let mut resolver = ResourceStubResolver::default();
                let mut rng = rand::rng();

                for n in 0..NUM_RES {
                    resolver.add_resource(
                        ResourceId::from_u128(n),
                        make_domain(&mut rng),
                        IpStack::Dual,
                    );
                }

                let needle = resolver
                    .dns_resources
                    .iter()
                    .choose(&mut rng)
                    .unwrap()
                    .pattern
                    .to_string();

                let needle = dns_types::DomainName::vec_from_str(&needle).unwrap();

                (resolver, needle)
            })
            .bench_refs(|(resolver, needle)| resolver.match_resource_linear(needle));
    }

    fn make_domain(rng: &mut impl RngExt) -> String {
        (0..rng.random_range(2..5))
            .map(|_| rand::distr::Alphanumeric.sample_string(rng, 3))
            .join(".")
    }
}
