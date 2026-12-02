//! Exports OpenTelemetry metrics over OTLP/HTTP to the endpoint the portal configures.

#![cfg_attr(test, allow(clippy::unwrap_used))]

mod pipeline;

use std::{
    pin::pin,
    sync::{Arc, Weak},
    task::{Context, Poll, ready},
    time::{Duration, Instant},
};

use anyhow::{Context as _, Result};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use bytes::Bytes;
use futures::{
    FutureExt as _, Stream,
    future::{Either, select},
};
use http::{StatusCode, header};
use http_client::{HttpClient, TlsConfig};
use opentelemetry::KeyValue;
use secrecy::{ExposeSecret as _, SecretString};
use socket_factory::{SocketFactory, TcpSocket};
use tokio::sync::watch;
use url::{Origin, Url};

pub use pipeline::install_meter_provider;

const MIN_EXPORT_INTERVAL: Duration = Duration::from_secs(10);
const EXPORT_TIMEOUT: Duration = Duration::from_secs(10);
const MEMORY_SAMPLE_INTERVAL: Duration = Duration::from_secs(10);

/// Handle to the thread exporting metrics to the portal.
///
/// Dropping the [`Exporter`] returned by [`Exporter::spawn`] makes the thread export once more and stop;
/// awaiting it also waits for that. A handle from [`Exporter::handle`] only configures the thread.
pub struct Exporter {
    config: Weak<watch::Sender<Option<Config>>>,
    /// Dropping the last sender stops the thread.
    _owner: Option<Arc<watch::Sender<Option<Config>>>>,
    thread: Option<async_runtime::ThreadOutput<()>>,
}

impl Exporter {
    /// Spawns the export thread, which samples the process' memory usage and exports nothing until [`Exporter::configure`] provides a token.
    pub fn spawn(socket_factory: Arc<dyn SocketFactory<TcpSocket>>) -> Self {
        let (config, rx) = watch::channel(None);
        let config = Arc::new(config);

        let thread = async_runtime::spawn_thread("fz-metrics-export", move || async move {
            tokio::spawn(sample_memory_usage());
            run(rx, socket_factory).await;
        });

        Self {
            config: Arc::downgrade(&config),
            _owner: Some(config),
            thread: Some(thread),
        }
    }

    /// Returns a handle that configures the same thread but neither stops nor flushes it when dropped.
    pub fn handle(&self) -> Self {
        Self {
            config: self.config.clone(),
            _owner: None,
            thread: None,
        }
    }

    /// Resolves once the export thread has stopped, with the reason.
    pub fn poll_thread_stopped(&mut self, cx: &mut Context<'_>) -> Poll<anyhow::Error> {
        let Some(thread) = self.thread.as_mut() else {
            return Poll::Pending;
        };
        let output = ready!(thread.poll_unpin(cx));
        self.thread = None;

        Poll::Ready(
            output
                .err()
                .unwrap_or_else(|| anyhow::Error::msg("Thread exited unexpectedly")),
        )
    }

    /// Applies the portal's metrics config; a `None` endpoint or token stops exporting.
    ///
    /// Only metrics whose name matches one of `patterns` are exported.
    pub fn configure(
        &self,
        endpoint: Option<&str>,
        export_interval_secs: u64,
        token: Option<SecretString>,
        patterns: Vec<String>,
    ) {
        let config = match endpoint
            .zip(token)
            .map(|(endpoint, token)| Config::new(endpoint, export_interval_secs, token, patterns))
            .transpose()
        {
            Ok(config) => config,
            Err(e) => {
                tracing::warn!("Invalid metrics config: {e:#}");

                None
            }
        };

        self.set_config(config);
    }

    /// Replaces the config; `None` stops exporting.
    pub fn set_config(&self, config: Option<Config>) {
        let Some(sender) = self.config.upgrade() else {
            return;
        };

        sender.send_replace(config);
    }

    /// Yields the current config and every one applied after it, until the export thread stops.
    pub fn config_updates(&self) -> impl Stream<Item = Option<Config>> + Send + 'static {
        let receiver = self.config.upgrade().map(|sender| {
            let mut receiver = sender.subscribe();
            receiver.mark_changed();

            receiver
        });

        futures::stream::unfold(receiver, |receiver| async move {
            let mut receiver = receiver?;
            receiver.changed().await.ok()?;
            let config = receiver.borrow_and_update().clone();

            Some((config, Some(receiver)))
        })
    }
}

impl IntoFuture for Exporter {
    type Output = ();
    type IntoFuture = futures::future::BoxFuture<'static, ()>;

    fn into_future(mut self) -> Self::IntoFuture {
        let thread = self.thread.take();
        drop(self);

        Box::pin(async move {
            let Some(thread) = thread else { return };

            if let Err(e) = thread.await {
                tracing::debug!("Metrics export thread failed: {e:#}");
            }
        })
    }
}

/// Where, how often and with which token to export, until the token expires.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(try_from = "RawConfig", into = "RawConfig")]
pub struct Config {
    endpoint: Url,
    interval: Duration,
    token: SecretString,
    patterns: Vec<String>,
    /// Shortly before the token's `exp`, so the last export still carries a valid token.
    valid_until: jiff::Timestamp,
}

#[derive(serde::Serialize, serde::Deserialize)]
struct RawConfig {
    endpoint: String,
    export_interval_secs: u64,
    token: String,
    patterns: Vec<String>,
}

impl TryFrom<RawConfig> for Config {
    type Error = anyhow::Error;

    fn try_from(raw: RawConfig) -> Result<Self> {
        let config = Self::new(
            &raw.endpoint,
            raw.export_interval_secs,
            SecretString::from(raw.token),
            raw.patterns,
        )?;

        Ok(config)
    }
}

impl From<Config> for RawConfig {
    fn from(config: Config) -> Self {
        Self {
            endpoint: config.endpoint.to_string(),
            export_interval_secs: config.interval.as_secs(),
            token: config.token.expose_secret().to_owned(),
            patterns: config.patterns,
        }
    }
}

impl Config {
    fn new(
        endpoint: &str,
        export_interval_secs: u64,
        token: SecretString,
        patterns: Vec<String>,
    ) -> Result<Self> {
        let endpoint = Url::parse(endpoint)
            .with_context(|| format!("Invalid metrics endpoint `{endpoint}`"))?;
        anyhow::ensure!(
            endpoint.scheme() == "https",
            "Metrics endpoint must use HTTPS"
        );
        let expires_at = token_expiry(&token)?;

        Ok(Self {
            endpoint,
            interval: Duration::from_secs(export_interval_secs).max(MIN_EXPORT_INTERVAL),
            token,
            patterns,
            valid_until: expires_at - EXPORT_TIMEOUT,
        })
    }

    fn is_expired(&self) -> bool {
        jiff::Timestamp::now() >= self.valid_until
    }

    fn expiry_deadline(&self) -> Instant {
        let remaining = self.valid_until.duration_since(jiff::Timestamp::now());

        Instant::now() + Duration::try_from(remaining).unwrap_or_default()
    }
}

/// Reads the `exp` claim of the JWT without verifying it; the export endpoint does that.
fn token_expiry(token: &SecretString) -> Result<jiff::Timestamp> {
    #[derive(serde::Deserialize)]
    struct Claims {
        exp: i64,
    }

    let payload = token
        .expose_secret()
        .split('.')
        .nth(1)
        .context("Metrics token is not a JWT")?;
    let payload = URL_SAFE_NO_PAD
        .decode(payload)
        .context("Metrics token payload is not base64url")?;
    let claims =
        serde_json::from_slice::<Claims>(&payload).context("Metrics token payload has no `exp`")?;
    let expires_at = jiff::Timestamp::from_second(claims.exp)?;

    Ok(expires_at)
}

async fn run(
    mut config: watch::Receiver<Option<Config>>,
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
) {
    let mut connection = Connection {
        socket_factory,
        client: None,
    };
    let mut last_export = Instant::now();
    let mut retry_at = Instant::now();
    let export_duration = otel_instruments::metrics_export_duration();
    let mut uptime = Uptime::new();

    loop {
        let Some(current) = config.borrow_and_update().clone() else {
            pipeline::discard();

            if config.changed().await.is_err() {
                return;
            }

            last_export = Instant::now();
            continue;
        };

        if current.is_expired() {
            tracing::debug!("Metrics token expired; waiting for a new one");
            pipeline::discard();

            if config.changed().await.is_err() {
                return;
            }

            last_export = Instant::now();
            continue;
        }

        let deadline = (last_export + current.interval)
            .max(retry_at)
            .min(current.expiry_deadline());

        match wait_until(deadline, &mut config).await {
            Wake::Deadline => {}
            Wake::ConfigChanged => continue,
            Wake::Closed => {
                match export(&current, &mut connection).await {
                    Ok(Some(response)) if !response.status().is_success() => {
                        tracing::debug!(status = %response.status(), "Failed to export metrics on shutdown");
                    }
                    Ok(_) => {}
                    Err(e) => tracing::debug!("Failed to export metrics on shutdown: {e:#}"),
                }

                return;
            }
        }

        last_export = Instant::now();
        uptime.record();

        let response = match export(&current, &mut connection).await {
            Ok(Some(response)) => response,
            Ok(None) => continue,
            Err(e) => {
                tracing::debug!("Failed to export metrics: {e:#}");
                export_duration.record(
                    last_export.elapsed().as_secs_f64(),
                    &otel_attributes::error_layers(&e),
                );
                continue;
            }
        };

        export_duration.record(
            last_export.elapsed().as_secs_f64(),
            &response_attributes(response.status()),
        );

        match Outcome::from_response(&response) {
            Outcome::Exported => {
                tracing::trace!("Exported metrics");
            }
            Outcome::TokenRejected => {
                tracing::debug!("Portal rejected metrics token; waiting for a new one");

                if config.changed().await.is_err() {
                    return;
                }
            }
            Outcome::RetryLater(retry_after) => {
                tracing::debug!(?retry_after, "Metrics export was deferred");

                retry_at = Instant::now() + retry_after.unwrap_or(current.interval);
            }
            Outcome::Failed(status) => {
                tracing::debug!(%status, body = %String::from_utf8_lossy(response.body()), "Failed to export metrics");
            }
        }
    }
}

async fn sample_memory_usage() {
    let memory_usage = otel_instruments::process_memory_usage();

    loop {
        match process_memory::usage() {
            Ok(bytes) => memory_usage.record(bytes, &[]),
            Err(e) => tracing::debug!("Failed to read memory usage: {e:#}"),
        }

        tokio::time::sleep(MEMORY_SAMPLE_INTERVAL).await;
    }
}

/// Counts wall-clock time since the exporter was spawned, including time spent asleep.
struct Uptime {
    counter: opentelemetry::metrics::Counter<u64>,
    counted_until: jiff::Timestamp,
}

impl Uptime {
    fn new() -> Self {
        Self {
            counter: otel_instruments::uptime(),
            counted_until: jiff::Timestamp::now(),
        }
    }

    fn record(&mut self) {
        let secs = jiff::Timestamp::now()
            .duration_since(self.counted_until)
            .as_secs()
            .max(0);

        self.counter.add(secs as u64, &[]);
        self.counted_until += jiff::SignedDuration::from_secs(secs);
    }
}

enum Wake {
    Deadline,
    ConfigChanged,
    Closed,
}

async fn wait_until(deadline: Instant, config: &mut watch::Receiver<Option<Config>>) -> Wake {
    let sleep = pin!(tokio::time::sleep_until(deadline.into()));
    let changed = pin!(config.changed());

    match select(sleep, changed).await {
        Either::Left(((), _)) => Wake::Deadline,
        Either::Right((Ok(()), _)) => Wake::ConfigChanged,
        Either::Right((Err(_), _)) => Wake::Closed,
    }
}

/// POSTs everything recorded since the last export that the config's patterns allow.
///
/// Returns `None` if nothing is left to export.
async fn export(
    config: &Config,
    connection: &mut Connection,
) -> Result<Option<http::Response<Bytes>>> {
    let Some(body) = pipeline::collect(&config.patterns)? else {
        return Ok(None);
    };

    let request = http::Request::builder()
        .method(http::Method::POST)
        .uri(config.endpoint.as_str())
        .header(
            header::AUTHORIZATION,
            format!("Bearer {}", config.token.expose_secret()),
        )
        .header(header::CONTENT_TYPE, "application/x-protobuf")
        .body(body)
        .context("Failed to build metrics request")?;

    let response = tokio::time::timeout(EXPORT_TIMEOUT, connection.send(&config.endpoint, request))
        .await
        .context("Metrics export timed out")??;

    Ok(Some(response))
}

#[derive(Debug, PartialEq)]
enum Outcome {
    Exported,
    TokenRejected,
    RetryLater(Option<Duration>),
    Failed(StatusCode),
}

impl Outcome {
    fn from_response(response: &http::Response<Bytes>) -> Self {
        match response.status() {
            status if status.is_success() => Self::Exported,
            StatusCode::UNAUTHORIZED => Self::TokenRejected,
            StatusCode::TOO_MANY_REQUESTS | StatusCode::SERVICE_UNAVAILABLE => {
                Self::RetryLater(retry_after(response))
            }
            status => Self::Failed(status),
        }
    }
}

fn response_attributes(status: StatusCode) -> Vec<KeyValue> {
    let status_code = KeyValue::new("http.response.status_code", i64::from(status.as_u16()));

    if status.is_success() {
        return vec![status_code];
    }

    vec![
        status_code,
        otel_attributes::error_type(status.as_str().to_owned()),
    ]
}

fn retry_after(response: &http::Response<Bytes>) -> Option<Duration> {
    let seconds = response
        .headers()
        .get(header::RETRY_AFTER)?
        .to_str()
        .ok()?
        .parse::<u64>()
        .ok()?;

    Some(Duration::from_secs(seconds))
}

/// A tunnel-bypassing connection to the metrics endpoint, re-established on demand.
struct Connection {
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    client: Option<(Origin, HttpClient)>,
}

impl Connection {
    async fn send(
        &mut self,
        endpoint: &Url,
        request: http::Request<Bytes>,
    ) -> Result<http::Response<Bytes>> {
        let client = self.client(endpoint).await?;
        let response = client.send_request(request)?.await;

        if response.is_err() {
            self.client = None;
        }

        response
    }

    async fn client(&mut self, endpoint: &Url) -> Result<HttpClient> {
        let origin = endpoint.origin();

        if let Some((_, client)) = self
            .client
            .as_ref()
            .filter(|(o, client)| *o == origin && !client.is_closed())
        {
            return Ok(client.clone());
        }

        let host = endpoint
            .host_str()
            .context("Metrics endpoint has no host")?
            .to_owned();
        let port = endpoint
            .port_or_known_default()
            .context("Metrics endpoint has no port")?;
        let addresses = tunnel_bypass_resolver::resolve(&host).await?;

        let client = HttpClient::new(
            host,
            port,
            addresses,
            TlsConfig::webpki_roots(),
            self.socket_factory.clone(),
        )
        .await
        .context("Failed to connect to metrics endpoint")?;
        self.client = Some((origin, client.clone()));

        Ok(client)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_rejects_plain_http_and_clamps_the_interval() {
        assert!(Config::new("http://otlp.firezone.dev/v1/metrics", 60, token(), vec![]).is_err());
        assert_eq!(
            Config::new("https://otlp.firezone.dev/v1/metrics", 0, token(), vec![])
                .unwrap()
                .interval,
            MIN_EXPORT_INTERVAL
        );
    }

    #[test]
    fn config_stops_short_of_the_token_expiry() {
        let endpoint = "https://otlp.firezone.dev/v1/metrics";

        assert_eq!(
            Config::new(endpoint, 60, token(), vec![])
                .unwrap()
                .valid_until,
            jiff::Timestamp::from_second(4_102_444_800).unwrap() - EXPORT_TIMEOUT
        );
        assert!(Config::new(endpoint, 60, SecretString::from("token"), vec![]).is_err());
    }

    #[test]
    fn outcome_reflects_the_portal_response() {
        assert_eq!(
            Outcome::from_response(&response(200, &[])),
            Outcome::Exported
        );
        assert_eq!(
            Outcome::from_response(&response(401, &[])),
            Outcome::TokenRejected
        );
        assert_eq!(
            Outcome::from_response(&response(429, &[(header::RETRY_AFTER, "30")])),
            Outcome::RetryLater(Some(Duration::from_secs(30)))
        );
        assert_eq!(
            Outcome::from_response(&response(503, &[(header::RETRY_AFTER, "30")])),
            Outcome::RetryLater(Some(Duration::from_secs(30)))
        );
        assert_eq!(
            Outcome::from_response(&response(413, &[])),
            Outcome::Failed(StatusCode::PAYLOAD_TOO_LARGE)
        );
    }

    fn token() -> SecretString {
        let claims = URL_SAFE_NO_PAD.encode(r#"{"exp":4102444800}"#);

        SecretString::from(format!("e30.{claims}.c2ln"))
    }

    fn response(status: u16, headers: &[(header::HeaderName, &str)]) -> http::Response<Bytes> {
        headers
            .iter()
            .fold(
                http::Response::builder().status(status),
                |builder, (name, value)| builder.header(name, *value),
            )
            .body(Bytes::new())
            .unwrap()
    }
}
