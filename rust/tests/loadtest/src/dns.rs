#[cfg(not(windows))]
#[path = "dns/unix.rs"]
mod resolver;

#[cfg(windows)]
#[path = "dns/windows.rs"]
mod resolver;

use anyhow::{Context as _, Result, ensure};
use clap::Parser;
use hickory_resolver::proto::rr::{Name, RecordType};
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use resolver::Resolver;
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

/// Transport protocols to pick from.
const TRANSPORTS: [Transport; 2] = [Transport::Udp, Transport::Tcp];

/// Default number of concurrent workers.
const DEFAULT_CONCURRENT: usize = 1;

/// Default test duration.
const DEFAULT_DURATION: Duration = Duration::from_secs(30);

/// Default pause between two lookups of the same worker.
const DEFAULT_INTERVAL: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, Copy)]
enum Transport {
    Udp,
    Tcp,
}

#[derive(Parser)]
pub struct Args {
    /// Domain to look up. Can be repeated. Overrides the config's `[dns]` domains.
    #[arg(long = "domain", value_name = "DOMAIN")]
    domains: Vec<Name>,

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
    let resolver = Resolver::from_system()?;

    tracing::info!(
        domains = ?config.domains,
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
async fn run_worker(resolver: Resolver, config: TestConfig, seed: u64) -> (usize, usize) {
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
        let transport = *TRANSPORTS
            .choose(&mut rng)
            .expect("should have at least one transport");

        total += 1;

        if let Err(e) = resolver
            .lookup(domain.clone(), record_type, transport, &mut rng)
            .await
        {
            failed += 1;
            tracing::warn!(%domain, %record_type, ?transport, "DNS lookup failed: {e:#}");
        }

        tokio::time::sleep(config.interval).await;
    }

    (total, failed)
}
