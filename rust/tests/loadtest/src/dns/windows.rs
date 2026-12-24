use anyhow::{Context as _, Result};
use hickory_resolver::proto::rr::{Name, RecordType};
use rand::rngs::StdRng;
use std::ptr;
use windows::Win32::Foundation::{DNS_ERROR_RCODE_NAME_ERROR, DNS_INFO_NO_RECORDS, WIN32_ERROR};
use windows::Win32::NetworkManagement::Dns::{
    DNS_QUERY_BYPASS_CACHE, DNS_QUERY_NO_HOSTS_FILE, DNS_QUERY_STANDARD, DNS_QUERY_TREAT_AS_FQDN,
    DNS_QUERY_USE_TCP_ONLY, DNS_TYPE, DnsFree, DnsFreeRecordList, DnsQuery_W,
};
use windows::core::HSTRING;

use super::Transport;

const NO_RECORDS: WIN32_ERROR = WIN32_ERROR(DNS_INFO_NO_RECORDS as u32);

/// Queries DNS through Windows' own resolver.
///
/// Clients direct queries to themselves with an NRPT rule, which only Windows' resolver follows.
#[derive(Clone)]
pub struct Resolver;

impl Resolver {
    #[expect(
        clippy::unnecessary_wraps,
        reason = "Signature must match other platforms"
    )]
    pub fn from_system() -> Result<Self> {
        Ok(Self)
    }

    pub async fn lookup(
        &self,
        domain: Name,
        record_type: RecordType,
        transport: Transport,
        _: &mut StdRng,
    ) -> Result<()> {
        tokio::task::spawn_blocking(move || query(&domain, record_type, transport))
            .await
            .context("DNS query panicked")?
    }
}

fn query(domain: &Name, record_type: RecordType, transport: Transport) -> Result<()> {
    let transport_options = match transport {
        Transport::Udp => DNS_QUERY_STANDARD,
        Transport::Tcp => DNS_QUERY_USE_TCP_ONLY,
    };
    let mut records = ptr::null_mut();

    // SAFETY: The name is a valid, null-terminated string and `records` outlives the call.
    let result = unsafe {
        DnsQuery_W(
            &HSTRING::from(domain.to_string()),
            DNS_TYPE(u16::from(record_type)),
            DNS_QUERY_BYPASS_CACHE
                | DNS_QUERY_NO_HOSTS_FILE
                | DNS_QUERY_TREAT_AS_FQDN
                | transport_options,
            None,
            &mut records,
            None,
        )
    };

    if !records.is_null() {
        // SAFETY: `DnsQuery_W` allocated the list and we don't use it afterwards.
        unsafe { DnsFree(Some(records.cast_const().cast()), DnsFreeRecordList) };
    }

    if result == DNS_ERROR_RCODE_NAME_ERROR || result == NO_RECORDS {
        return Ok(());
    }

    result.ok().context("Query failed")
}
