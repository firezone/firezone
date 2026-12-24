use anyhow::{Context as _, Result, bail, ensure};
use clap::Parser;
use hickory_resolver::TokioResolver;
use hickory_resolver::config::{NameServerConfig, ResolverConfig};
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::proto::rr::{Name, RecordType};
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rand::seq::IndexedRandom as _;
use serde::Deserialize;
use std::net::SocketAddr;
use std::str::FromStr;
use std::time::Duration;
use tokio::time::Instant;
use tracing::Instrument as _;

/// Default number of concurrent workers.
const DEFAULT_CONCURRENT: usize = 1;

/// Default test duration.
const DEFAULT_DURATION: Duration = Duration::from_secs(30);

/// Default pause between two lookups of the same worker.
const DEFAULT_INTERVAL: Duration = Duration::from_secs(1);

#[derive(Parser)]
pub struct Args {
    /// Record to look up as `TYPE:NAME`, e.g. `SRV:_imaps._tcp.gmail.com`. Can be repeated.
    /// Overrides the config's `[dns]` queries.
    #[arg(long = "query", value_name = "TYPE:NAME")]
    queries: Vec<Query>,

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

/// A record to look up, written as `TYPE:NAME`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(try_from = "String")]
pub struct Query {
    record_type: RecordType,
    name: Name,
}

impl FromStr for Query {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self> {
        let (record_type, name) = s
            .split_once(':')
            .with_context(|| format!("DNS query must be in format 'TYPE:NAME', got: '{s}'"))?;

        let record_type = record_type
            .parse()
            .with_context(|| format!("invalid DNS record type '{record_type}'"))?;
        let mut name = name
            .parse::<Name>()
            .with_context(|| format!("invalid DNS name '{name}'"))?;
        name.set_fqdn(true); // Don't apply the system's search domains.

        Ok(Self { record_type, name })
    }
}

impl TryFrom<String> for Query {
    type Error = anyhow::Error;

    fn try_from(s: String) -> Result<Self> {
        s.parse()
    }
}

/// Resolved DNS test parameters (ready to execute).
#[derive(Debug, Clone)]
pub struct TestConfig {
    pub queries: Vec<Query>,
    pub server: Option<SocketAddr>,
    pub concurrent: usize,
    pub duration: Duration,
    pub interval: Duration,
}

/// Build a [`TestConfig`] from CLI args, filling unspecified values from `base`.
fn merge(args: Args, base: Option<TestConfig>) -> Result<TestConfig> {
    let base = base.as_ref();

    let queries = if args.queries.is_empty() {
        base.map(|b| b.queries.clone())
            .context("--query is required (or add [dns] to the config)")?
    } else {
        args.queries
    };

    Ok(TestConfig {
        queries,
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
/// Fails if any lookup doesn't return at least one record of the requested type.
pub async fn run_with_config(config: TestConfig, seed: u64) -> Result<()> {
    let resolver = build_resolver(config.server)?;

    tracing::info!(
        queries = ?config.queries,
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

/// Looks up random queries until the test is over, returning the number of total and failed lookups.
async fn run_worker(resolver: TokioResolver, config: TestConfig, seed: u64) -> (usize, usize) {
    let mut rng = StdRng::seed_from_u64(seed);
    let start = Instant::now();
    let mut total = 0;
    let mut failed = 0;

    while start.elapsed() < config.duration {
        let query = config
            .queries
            .choose(&mut rng)
            .expect("should have at least one query");

        total += 1;

        if let Err(e) = lookup(&resolver, query).await {
            failed += 1;
            tracing::warn!(name = %query.name, r#type = %query.record_type, "DNS lookup failed: {e:#}");
        }

        tokio::time::sleep(config.interval).await;
    }

    (total, failed)
}

async fn lookup(resolver: &TokioResolver, query: &Query) -> Result<()> {
    let lookup = resolver
        .lookup(query.name.clone(), query.record_type)
        .await?;

    ensure!(
        lookup
            .answers()
            .iter()
            .any(|r| r.record_type() == query.record_type),
        "Response has no {} record",
        query.record_type
    );

    Ok(())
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
    options.attempts = 0; // A retry would hide a lost response.

    builder.build().context("Failed to build DNS resolver")
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_resolver::proto::op::{Message, ResponseCode};
    use hickory_resolver::proto::rr::rdata::TXT;
    use hickory_resolver::proto::rr::{RData, Record};

    #[test]
    fn parses_query() {
        let query = "SRV:_mongodb._tcp.example.com".parse::<Query>().unwrap();

        assert_eq!(query.record_type, RecordType::SRV);
        assert_eq!(query.name.to_string(), "_mongodb._tcp.example.com.");
    }

    #[test]
    fn rejects_invalid_queries() {
        assert!("example.com".parse::<Query>().is_err());
        assert!("NOPE:example.com".parse::<Query>().is_err());
    }

    #[tokio::test]
    async fn succeeds_if_all_lookups_return_records() {
        run_with_config(test_config(&["TXT:example.com"]).await, 0)
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn fails_if_a_lookup_returns_no_records() {
        let error = run_with_config(test_config(&["SRV:example.com"]).await, 0)
            .await
            .unwrap_err();

        assert_eq!(error.to_string(), "1 of 1 DNS lookups failed");
    }

    /// Config for a single lookup against a server that only has TXT records.
    async fn test_config(queries: &[&str]) -> TestConfig {
        let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let server = socket.local_addr().unwrap();

        tokio::spawn(async move {
            let mut buf = [0u8; 1500];

            loop {
                let (len, from) = socket.recv_from(&mut buf).await.unwrap();
                let request = Message::from_vec(&buf[..len]).unwrap();
                let query = request.queries[0].clone();
                let is_txt = query.query_type() == RecordType::TXT;

                let mut response = Message::response(request.metadata.id, request.metadata.op_code);
                response.add_query(query.clone());

                if is_txt {
                    response.add_answer(Record::from_rdata(
                        query.name().clone(),
                        1,
                        RData::TXT(TXT::try_from("hello".to_owned()).unwrap()),
                    ));
                } else {
                    response.metadata.response_code = ResponseCode::NXDomain;
                }

                socket
                    .send_to(&response.to_vec().unwrap(), from)
                    .await
                    .unwrap();
            }
        });

        TestConfig {
            queries: queries.iter().map(|q| q.parse().unwrap()).collect(),
            server: Some(server),
            concurrent: 1,
            duration: Duration::from_millis(50),
            interval: Duration::from_millis(100),
        }
    }
}
