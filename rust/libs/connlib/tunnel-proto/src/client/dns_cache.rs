use jiff::{SignedDuration, Timestamp};
use opentelemetry::metrics::Histogram;
use std::time::Duration;
use std::{fmt, mem, net::IpAddr};

use dns_types::{DomainName, RecordType, ResponseBuilder, ResponseCode, Ttl};
use dns_types::{OwnedRecord, Query};
use dns_types::{Response, prelude::*};

use crate::expiring_map::{self, ExpiringMap};
use crate::otel;

#[derive(Debug)]
pub struct DnsCache {
    inner: ExpiringMap<(DomainName, RecordType), CachedResponse>,

    requery_interval: Histogram<f64>,
}

#[derive(Debug)]
struct CachedResponse {
    response: Response,
    last_served_at: Timestamp,
}

impl Default for DnsCache {
    fn default() -> Self {
        Self {
            inner: Default::default(),
            requery_interval: otel_instruments::dns_cache_requery_interval(),
        }
    }
}

impl DnsCache {
    pub fn try_answer(&mut self, query: &Query, now: Timestamp) -> Option<Response> {
        let domain = query.domain();
        let qtype = query.qtype();
        let key = (domain.clone(), qtype);

        let entry = self.inner.get(&key)?;
        let ttl = entry.expires_at.duration_since(entry.inserted_at);

        let records = entry.value.response.records().map(|r| {
            let original_ttl = r.ttl();
            let elapsed = now
                .duration_since(entry.inserted_at)
                .max(SignedDuration::ZERO);
            let new_ttl =
                original_ttl.saturating_sub(Ttl::from_duration_lossy(elapsed.unsigned_abs()));

            OwnedRecord::new(
                r.owner().flatten_into(),
                r.class(),
                new_ttl,
                r.into_data().flatten_into(),
            )
        });

        let response = ResponseBuilder::for_query(query, ResponseCode::NOERROR)
            .with_records(records)
            .with_note(entry.value.response.note().map(ToOwned::to_owned))
            .build();

        let cached = self.inner.get_mut(&key)?;
        let last_served_at = mem::replace(&mut cached.last_served_at, now);
        let since_last_served = now.duration_since(last_served_at).max(SignedDuration::ZERO);

        self.requery_interval.record(
            since_last_served.as_secs_f64() / ttl.as_secs_f64(),
            &[otel::attr::dns_question_type(qtype)],
        );

        tracing::trace!(%domain, records = ?fmt_friendly_records(&response), remaining_ttl = ?response.ttl(qtype), "Cache hit");

        Some(response)
    }

    pub fn flush(&mut self, reason: &'static str) {
        tracing::trace!("Flushing DNS cache ({reason})");

        self.inner.clear();
    }

    pub fn insert(&mut self, domain: DomainName, response: &dns_types::Response, now: Timestamp) {
        let qtype = response.qtype();

        if response.response_code() != dns_types::ResponseCode::NOERROR {
            tracing::trace!("Refusing to cache failed response");
            return;
        }

        if response.truncated() {
            tracing::trace!("Refusing to cache truncated response");
            return;
        }

        if response.records().count() == 0 {
            tracing::trace!("Cannot cache response without entries");
            return;
        }

        let Some(ttl) = response.ttl(qtype) else {
            tracing::trace!(?response, "Cannot cache DNS response without a TTL");
            return;
        };

        if ttl < Duration::from_secs(5) {
            tracing::trace!("Refusing to cache response with TTL < 5s");
            return;
        }

        tracing::trace!(%domain, %qtype, records = ?fmt_friendly_records(response), ?ttl, "New entry");

        let ttl = SignedDuration::try_from(ttl).expect("DNS TTLs are at most `u32::MAX` seconds");

        self.inner.insert(
            (domain, qtype),
            CachedResponse {
                response: response.clone(),
                last_served_at: now,
            },
            now,
            ttl,
        );
    }

    pub fn handle_timeout(&mut self, now: Timestamp) {
        self.inner.handle_timeout(now);

        while let Some(event) = self.inner.poll_event() {
            let expiring_map::Event::EntryExpired {
                key: (domain, qtype),
                value: CachedResponse { response, .. },
            } = event;

            tracing::trace!(%domain, %qtype, records = ?fmt_friendly_records(&response), "Entry expired");
        }
    }

    pub fn poll_timeout(&self) -> Option<Timestamp> {
        self.inner.poll_timeout()
    }
}

#[expect(
    clippy::wildcard_enum_match_arm,
    reason = "We don't want to enumerate all record types."
)]
fn fmt_friendly_records(response: &Response) -> Vec<FmtFriendlyRecord<'_>> {
    response
        .records()
        .map(|r| match r.into_data() {
            dns_types::RecordData::A(a) => FmtFriendlyRecord::Ip(a.addr().into()),
            dns_types::RecordData::Aaaa(aaaa) => FmtFriendlyRecord::Ip(aaaa.addr().into()),
            dns_types::RecordData::Cname(cname) => {
                FmtFriendlyRecord::Domain(cname.cname().flatten_into())
            }
            other => FmtFriendlyRecord::Other(other),
        })
        .collect::<Vec<_>>()
}

// Wrapper around `RecordData` that is more friendly to look at in the logs.
enum FmtFriendlyRecord<'a> {
    Ip(IpAddr),
    Domain(dns_types::DomainName),
    Other(dns_types::RecordData<'a>),
}

impl fmt::Debug for FmtFriendlyRecord<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FmtFriendlyRecord::Ip(ip_addr) => ip_addr.fmt(f),
            FmtFriendlyRecord::Domain(name) => name.fmt(f),
            FmtFriendlyRecord::Other(all_record_data) => all_record_data.fmt(f),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{iter, net::Ipv4Addr};

    use connlib_model::{IpStack, ResourceId};
    use dns_types::{RecordType, ResponseCode, records};

    use crate::dns::{ResourceStubResolver, resource_stub_resolver::ResolveStrategy};

    use super::*;

    const T0: Timestamp = Timestamp::UNIX_EPOCH;

    #[test]
    fn cache_hit_decrements_ttl() {
        let mut cache = DnsCache::default();
        let mut now = T0;

        let domain = DomainName::vec_from_str("example.com").unwrap();
        let query1 = Query::new(domain.clone(), RecordType::A);
        let response = dns_types::ResponseBuilder::for_query(&query1, ResponseCode::NOERROR)
            .with_records(iter::once((
                domain.clone(),
                3600,
                records::a(Ipv4Addr::LOCALHOST),
            )))
            .build();

        cache.insert(domain.clone(), &response, now);

        now += Duration::from_secs(100);

        let query2 = Query::new(domain, RecordType::A);

        let response = cache.try_answer(&query2, now).unwrap();

        assert_eq!(
            response.ttl(RecordType::A).unwrap(),
            Duration::from_secs(3500)
        );
        assert_eq!(response.id(), query2.id());
    }

    #[test]
    fn cache_with_multiple_ttls_calculates_correctly() {
        let mut cache = DnsCache::default();
        let mut now = T0;

        let domain = DomainName::vec_from_str("example.com").unwrap();
        let query1 = Query::new(domain.clone(), RecordType::A);

        // Create a response with two A records with different TTLs
        let response = dns_types::ResponseBuilder::for_query(&query1, ResponseCode::NOERROR)
            .with_records(vec![
                (domain.clone(), 1800, records::a(Ipv4Addr::new(1, 1, 1, 1))),
                (domain.clone(), 3600, records::a(Ipv4Addr::new(2, 2, 2, 2))),
            ])
            .build();

        cache.insert(domain.clone(), &response, now);

        // Advance time by 100 seconds
        now += Duration::from_secs(100);

        let query2 = Query::new(domain, RecordType::A);
        let response = cache.try_answer(&query2, now).unwrap();

        // Both records should have their TTLs reduced by 100 seconds
        let ttls: Vec<_> = response.records().map(|r| r.ttl().as_secs()).collect();

        assert_eq!(ttls, vec![1700, 3500]);
    }

    #[test]
    fn cache_hit_notes_what_the_answer_lists_to_queries_with_edns() {
        let mut cache = DnsCache::default();
        let domain = DomainName::vec_from_str("all-devices.firezone.network").unwrap();
        let laptop = DomainName::vec_from_str("laptop.firezone.network").unwrap();
        let query = Query::new(domain.clone(), RecordType::PTR);
        let response = dns_types::ResponseBuilder::for_query(&query, ResponseCode::NOERROR)
            .with_records(iter::once((domain.clone(), 30, records::ptr(laptop))))
            .with_note(Some("Lists 1 of 2 names".to_owned()))
            .build();
        cache.insert(domain, &response, T0);

        let with_edns = cache.try_answer(&query.clone().with_edns(), T0).unwrap();
        let without_edns = cache.try_answer(&query, T0).unwrap();

        assert_eq!(on_the_wire(with_edns).note(), Some("Lists 1 of 2 names"));
        assert_eq!(on_the_wire(without_edns).note(), None);
    }

    #[test]
    fn does_not_cache_response_from_stub_resolver() {
        let mut resolver = ResourceStubResolver::default();
        let mut cache = DnsCache::default();

        resolver.add_resource(
            ResourceId::from_u128(1),
            "example.com".to_owned(),
            IpStack::Dual,
        );

        let query = Query::new("example.com".parse().unwrap(), RecordType::A);

        let ResolveStrategy::LocalResponse { response, .. } =
            resolver.handle_query(&query, jiff::Timestamp::UNIX_EPOCH)
        else {
            panic!("Unexpected result")
        };
        cache.insert("example.com".parse().unwrap(), &response, T0);

        let result = cache.try_answer(&query, T0);

        assert!(result.is_none());
    }

    #[test]
    fn cache_hit_moves_last_served_at() {
        let mut cache = DnsCache::default();
        let domain = DomainName::vec_from_str("example.com").unwrap();
        let query = Query::new(domain.clone(), RecordType::A);
        let response = dns_types::ResponseBuilder::for_query(&query, ResponseCode::NOERROR)
            .with_records(iter::once((
                domain.clone(),
                300,
                records::a(Ipv4Addr::LOCALHOST),
            )))
            .build();
        let key = (domain.clone(), RecordType::A);

        cache.insert(domain, &response, T0);
        assert_eq!(cache.inner.get(&key).unwrap().value.last_served_at, T0);

        let t1 = T0 + Duration::from_secs(100);
        cache.try_answer(&query, t1).unwrap();
        assert_eq!(cache.inner.get(&key).unwrap().value.last_served_at, t1);

        let t2 = t1 + Duration::from_millis(5);
        cache.try_answer(&query, t2).unwrap();
        assert_eq!(cache.inner.get(&key).unwrap().value.last_served_at, t2);
    }

    fn on_the_wire(response: Response) -> Response {
        Response::parse(&response.into_bytes(u16::MAX)).unwrap()
    }
}
