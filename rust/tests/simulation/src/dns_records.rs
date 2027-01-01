use std::collections::{BTreeMap, BTreeSet};
use std::iter;
use std::net::IpAddr;

use dns_types::prelude::*;
use dns_types::{DomainName, OwnedRecordData, RecordType};

const MAX_CNAME_CHAIN_LEN: usize = 8;

#[derive(Debug, Default, Clone)]
pub(crate) struct DnsRecords {
    inner: BTreeMap<DomainName, BTreeSet<OwnedRecordData>>,
}

impl DnsRecords {
    pub(crate) fn domain_ips_iter(&self, name: &DomainName) -> impl Iterator<Item = IpAddr> + '_ {
        self.resolve(name).filter_map(|r| record_ip(&r))
    }

    pub(crate) fn ips_iter(&self) -> impl Iterator<Item = IpAddr> + '_ {
        self.inner.values().flatten().filter_map(record_ip)
    }

    /// The records at the end of `name`'s CNAME chain.
    pub(crate) fn resolve(&self, name: &DomainName) -> impl Iterator<Item = OwnedRecordData> + '_ {
        let canonical = self.cname_chain(name).last().cloned();

        self.inner
            .get(canonical.as_ref().unwrap_or(name))
            .into_iter()
            .flatten()
            .cloned()
    }

    /// The answer a recursive resolver gives to a `qtype` query for `name`: the CNAME chain
    /// followed by the records of `qtype` at its end.
    pub(crate) fn answer(
        &self,
        name: &DomainName,
        qtype: RecordType,
    ) -> Vec<(DomainName, OwnedRecordData)> {
        let chain = self.cname_chain(name);
        let canonical = chain.last().unwrap_or(name).clone();

        iter::once(name)
            .chain(&chain)
            .zip(&chain)
            .map(|(owner, target)| (owner.clone(), dns_types::records::cname(target.clone())))
            .chain(
                self.resolve(name)
                    .filter(|r| r.rtype() == qtype)
                    .map(|r| (canonical.clone(), r)),
            )
            .collect()
    }

    /// Points `name` at its records through a chain of CNAMEs via `aliases`.
    pub(crate) fn alias(&mut self, name: &DomainName, aliases: Vec<DomainName>) {
        let Some(canonical) = aliases.last() else {
            return;
        };
        let Some(records) = self.inner.remove(name) else {
            return;
        };

        self.inner.insert(canonical.clone(), records);
        for (owner, target) in iter::once(name).chain(&aliases).zip(&aliases) {
            self.inner.insert(
                owner.clone(),
                BTreeSet::from([dns_types::records::cname(target.clone())]),
            );
        }
    }

    /// The names `name` points to through CNAMEs, in order.
    fn cname_chain(&self, name: &DomainName) -> Vec<DomainName> {
        iter::successors(Some(name.clone()), |owner| {
            self.inner.get(owner)?.iter().find_map(cname_target)
        })
        .skip(1)
        .take(MAX_CNAME_CHAIN_LEN)
        .collect()
    }

    pub(crate) fn domains_iter(&self) -> impl Iterator<Item = DomainName> + '_ {
        self.inner.keys().cloned()
    }

    pub(crate) fn merge(&mut self, other: Self) {
        for (domain, records) in other.inner {
            self.inner.entry(domain).or_default().extend(records);
        }
    }

    pub(crate) fn replace(&mut self, domain: DomainName, records: BTreeSet<OwnedRecordData>) {
        self.inner.insert(domain, records);
    }

    pub(crate) fn domain_rtypes(&self, name: &DomainName) -> BTreeSet<RecordType> {
        self.resolve(name).map(|r| r.rtype()).collect()
    }
}

impl<I> From<I> for DnsRecords
where
    BTreeMap<DomainName, BTreeSet<OwnedRecordData>>: From<I>,
{
    fn from(value: I) -> Self {
        Self {
            inner: BTreeMap::from(value),
        }
    }
}

impl FromIterator<(DomainName, BTreeSet<OwnedRecordData>)> for DnsRecords {
    fn from_iter<T: IntoIterator<Item = (DomainName, BTreeSet<OwnedRecordData>)>>(iter: T) -> Self {
        iter.into_iter()
            .fold(Self::default(), |mut records, (domain, next)| {
                records.inner.entry(domain).or_default().extend(next);

                records
            })
    }
}

pub(crate) fn record_ip(record: &OwnedRecordData) -> Option<IpAddr> {
    #[expect(clippy::wildcard_enum_match_arm)]
    match record {
        OwnedRecordData::A(a) => Some(a.addr().into()),
        OwnedRecordData::Aaaa(aaaa) => Some(aaaa.addr().into()),
        _ => None,
    }
}

fn cname_target(record: &OwnedRecordData) -> Option<DomainName> {
    #[expect(clippy::wildcard_enum_match_arm)]
    match record {
        OwnedRecordData::Cname(cname) => Some(cname.cname().clone()),
        _ => None,
    }
}
