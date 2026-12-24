use anyhow::{Context as _, Result, bail, ensure};
use clap::Parser;
use hickory_resolver::TokioResolver;
use hickory_resolver::config::{NameServerConfig, ResolveHosts, ResolverConfig};
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::net::{DnsError, NetError};
use hickory_resolver::proto::op::ResponseCode;
use hickory_resolver::proto::rr::{Name, RecordType};
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use std::net::SocketAddr;
use std::time::Duration;
use tokio::time::Instant;
use tracing::Instrument as _;

/// Record types to pick from, regardless of how Clients currently handle them.
const RECORD_TYPES: &[RecordType] = &[
    RecordType::A,
    RecordType::AAAA,
    RecordType::CAA,
    RecordType::CNAME,
    RecordType::HTTPS,
    RecordType::MX,
    RecordType::NAPTR,
    RecordType::NS,
    RecordType::PTR,
    RecordType::SOA,
    RecordType::SRV,
    RecordType::SVCB,
    RecordType::TLSA,
    RecordType::TXT,
];

/// Default number of concurrent workers.
const DEFAULT_CONCURRENT: usize = 1;

/// Default test duration.
const DEFAULT_DURATION: Duration = Duration::from_secs(30);

/// Default pause between two lookups of the same worker.
const DEFAULT_INTERVAL: Duration = Duration::from_secs(1);

#[derive(Parser)]
pub struct Args {
    /// Domain to look up. Can be repeated. Overrides the config's `[dns]` domains.
    #[arg(long = "domain", value_name = "DOMAIN")]
    domains: Vec<Name>,

    /// DNS server to query (`ip:port`). Defaults to the system's; required on Windows.
    #[arg(long)]
    server: Option<SocketAddr>,

    /// Number of concurrent workers
    #[arg(short = 'c', long)]
    concurrent: Option<usize>,

    /// How long to keep sending queries (e.g., 30s, 5m)
    #[arg(short = 'd', long, value_parser = crate::cli::parse_duration)]
    duration: Option<Duration>,

    /// How long each worker waits between two lookups (e.g., 500ms, 1s)
    #[arg(long, value_parser = crate::cli::parse_duration)]
    interval: Option<Duration>,
}

/// Resolved DNS test parameters (ready to execute).
#[derive(Debug, Clone)]
pub struct TestConfig {
    pub domains: Vec<Name>,
    pub server: Option<SocketAddr>,
    pub concurrent: usize,
    pub duration: Duration,
    pub interval: Duration,
}

/// Build a [`TestConfig`] from CLI args, filling unspecified values from `base`.
fn merge(args: Args, base: Option<TestConfig>) -> Result<TestConfig> {
    let base = base.as_ref();

    let domains = if args.domains.is_empty() {
        base.map(|b| b.domains.clone())
            .context("--domain is required (or add [dns] to the config)")?
    } else {
        args.domains
    };

    Ok(TestConfig {
        domains,
        server: args.server.or_else(|| base.and_then(|b| b.server)),
        concurrent: args
            .concurrent
            .or_else(|| base.map(|b| b.concurrent))
            .unwrap_or(DEFAULT_CONCURRENT),
        duration: args
            .duration
            .or_else(|| base.map(|b| b.duration))
            .unwrap_or(DEFAULT_DURATION),
        interval: args
            .interval
            .or_else(|| base.map(|b| b.interval))
            .unwrap_or(DEFAULT_INTERVAL),
    })
}

/// Run DNS test from CLI args merged over an optional config base.
pub async fn run_with_args(args: Args, base: Option<TestConfig>, seed: u64) -> Result<()> {
    run_with_config(merge(args, base)?, seed).await
}

/// Run DNS test from resolved config.
///
/// Fails if any lookup gets no answer or an error like `SERVFAIL`.
/// Not having any records is a valid answer.
pub async fn run_with_config(config: TestConfig, seed: u64) -> Result<()> {
    let resolver = build_resolver(config.server)?;

    tracing::info!(
        domains = ?config.domains,
        server = ?config.server,
        concurrent = config.concurrent,
        duration = ?config.duration,
        %seed,
        "Starting DNS test"
    );

    let mut workers = tokio::task::JoinSet::new();

    for id in 0..config.concurrent {
        workers.spawn(
            run_worker(
                resolver.clone(),
                config.clone(),
                seed.wrapping_add(id as u64),
            )
            .instrument(tracing::info_span!("worker", %id)),
        );
    }

    let (total, failed) = workers
        .join_all()
        .await
        .into_iter()
        .fold((0, 0), |(total, failed), (t, f)| (total + t, failed + f));

    ensure!(failed == 0, "{failed} of {total} DNS lookups failed");

    tracing::info!(%total, "DNS test complete");

    Ok(())
}

/// Looks up random records until the test is over, returning the number of total and failed lookups.
async fn run_worker(resolver: TokioResolver, config: TestConfig, seed: u64) -> (usize, usize) {
    let mut rng = StdRng::seed_from_u64(seed);
    let start = Instant::now();
    let mut total = 0;
    let mut failed = 0;

    while start.elapsed() < config.duration {
        let mut domain = config
            .domains
            .choose(&mut rng)
            .expect("should have at least one domain")
            .clone();
        domain.set_fqdn(true); // Don't apply the system's search domains.
        let record_type = *RECORD_TYPES
            .choose(&mut rng)
            .expect("should have at least one record type");

        total += 1;

        if let Err(e) = lookup(&resolver, &domain, record_type).await {
            failed += 1;
            tracing::warn!(%domain, %record_type, "DNS lookup failed: {e:#}");
        }

        tokio::time::sleep(config.interval).await;
    }

    (total, failed)
}

async fn lookup(resolver: &TokioResolver, domain: &Name, record_type: RecordType) -> Result<()> {
    match resolver.lookup(domain.clone(), record_type).await {
        Ok(_) => Ok(()),
        Err(NetError::Dns(DnsError::NoRecordsFound(no_records)))
            if matches!(
                no_records.response_code,
                ResponseCode::NoError | ResponseCode::NXDomain
            ) =>
        {
            Ok(())
        }
        Err(e) => Err(e.into()),
    }
}

fn build_resolver(server: Option<SocketAddr>) -> Result<TokioResolver> {
    let mut builder = match server {
        Some(server) => {
            let mut name_server = NameServerConfig::udp_and_tcp(server.ip());
            for connection in &mut name_server.connections {
                connection.port = server.port();
            }

            TokioResolver::builder_with_config(
                ResolverConfig::from_parts(None, vec![], vec![name_server]),
                TokioRuntimeProvider::default(),
            )
        }
        // The resolver ignores the NRPT rule that directs queries to Firezone.
        None if cfg!(windows) => bail!("A DNS server must be specified on Windows"),
        None => TokioResolver::builder_tokio().context("Failed to read system DNS config")?,
    };

    let options = builder.options_mut();
    options.cache_size = 0;
    options.use_hosts_file = ResolveHosts::Never;
    options.attempts = 0; // A retry would hide a lost response.

    builder.build().context("Failed to build DNS resolver")
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_resolver::proto::op::Message;

    #[tokio::test]
    async fn answers_without_records_are_successful() {
        for code in [ResponseCode::NoError, ResponseCode::NXDomain] {
            run_with_config(test_config(code).await, 0).await.unwrap();
        }
    }

    #[tokio::test]
    async fn servfail_is_a_failure() {
        let error = run_with_config(test_config(ResponseCode::ServFail).await, 0)
            .await
            .unwrap_err();

        assert_eq!(error.to_string(), "1 of 1 DNS lookups failed");
    }

    /// Config for a single lookup against a server that answers with `code` and no records.
    async fn test_config(code: ResponseCode) -> TestConfig {
        let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let server = socket.local_addr().unwrap();

        tokio::spawn(async move {
            let mut buf = [0u8; 1500];

            loop {
                let (len, from) = socket.recv_from(&mut buf).await.unwrap();
                let request = Message::from_vec(&buf[..len]).unwrap();

                let mut response = Message::response(request.metadata.id, request.metadata.op_code);
                response.add_query(request.queries[0].clone());
                response.metadata.response_code = code;

                socket
                    .send_to(&response.to_vec().unwrap(), from)
                    .await
                    .unwrap();
            }
        });

        TestConfig {
            domains: vec!["example.com".parse().unwrap()],
            server: Some(server),
            concurrent: 1,
            duration: Duration::from_millis(50),
            interval: Duration::from_millis(100),
        }
    }
}
