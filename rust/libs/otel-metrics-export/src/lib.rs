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
    FutureExt as _,
    future::{Either, select},
};
use http::{StatusCode, header};
use http_client::{HttpClient, TlsConfig};
use opentelemetry::KeyValue;
use secrecy::{ExposeSecret as _, SecretString};
use socket_factory::{SocketFactory, TcpSocket};
use tokio::sync::{mpsc, oneshot, watch};
use url::{Origin, Url};

pub use pipeline::install_meter_provider;

const MIN_EXPORT_INTERVAL: Duration = Duration::from_secs(10);
const EXPORT_TIMEOUT: Duration = Duration::from_secs(10);
const MEMORY_SAMPLE_INTERVAL: Duration = Duration::from_secs(10);

/// Owns the thread exporting metrics to the portal.
///
/// Dropping it makes the thread export once more and stop; awaiting it also waits for that.
pub struct Exporter {
    config: Arc<watch::Sender<Option<Config>>>,
    flush: mpsc::UnboundedSender<oneshot::Sender<()>>,
    sessions: Arc<parking_lot::Mutex<SessionClock>>,
    thread: Option<async_runtime::ThreadOutput<()>>,
}

/// Configures and flushes the export thread of an [`Exporter`] without keeping it alive.
#[derive(Clone)]
pub struct ExporterHandle {
    config: Weak<watch::Sender<Option<Config>>>,
    flush: mpsc::UnboundedSender<oneshot::Sender<()>>,
    sessions: Arc<parking_lot::Mutex<SessionClock>>,
}

/// Counts towards `connlib.uptime` until dropped.
pub struct Session {
    sessions: Arc<parking_lot::Mutex<SessionClock>>,
}

impl Exporter {
    /// Spawns the export thread, which samples the process' memory usage and exports nothing until [`Exporter::configure`] provides a token.
    pub fn spawn(socket_factory: Arc<dyn SocketFactory<TcpSocket>>) -> Self {
        let (config, rx) = watch::channel(None);
        let (flush, flush_rx) = mpsc::unbounded_channel();
        let sessions = Arc::new(parking_lot::Mutex::new(SessionClock::default()));

        let thread = async_runtime::spawn_thread("fz-metrics-export", {
            let sessions = sessions.clone();

            move || async move {
                tokio::spawn(sample_memory_usage());
                run(rx, flush_rx, socket_factory, sessions).await;
            }
        });

        Self {
            config: Arc::new(config),
            flush,
            sessions,
            thread: Some(thread),
        }
    }

    pub fn handle(&self) -> ExporterHandle {
        ExporterHandle {
            config: Arc::downgrade(&self.config),
            flush: self.flush.clone(),
            sessions: self.sessions.clone(),
        }
    }

    /// See [`ExporterHandle::start_session`].
    pub fn start_session(&self) -> Session {
        Session::start(self.sessions.clone())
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

    /// See [`ExporterHandle::configure`].
    pub fn configure(
        &self,
        endpoint: Option<&str>,
        export_interval_secs: u64,
        token: Option<SecretString>,
        patterns: Vec<String>,
    ) {
        self.config.send_replace(parse_config(
            endpoint,
            export_interval_secs,
            token,
            patterns,
        ));
    }
}

impl ExporterHandle {
    /// Starts counting `connlib.uptime` until the returned [`Session`] is dropped.
    pub fn start_session(&self) -> Session {
        Session::start(self.sessions.clone())
    }

    /// Exports everything recorded so far without stopping the thread; resolves once that export is done.
    pub fn flush(&self) -> impl Future<Output = ()> + use<> {
        let (tx, rx) = oneshot::channel();
        let _ = self.flush.send(tx);

        async move {
            let _ = rx.await;
        }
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
        let Some(sender) = self.config.upgrade() else {
            return;
        };

        sender.send_replace(parse_config(
            endpoint,
            export_interval_secs,
            token,
            patterns,
        ));
    }
}

fn parse_config(
    endpoint: Option<&str>,
    export_interval_secs: u64,
    token: Option<SecretString>,
    patterns: Vec<String>,
) -> Option<Config> {
    endpoint
        .zip(token)
        .map(|(endpoint, token)| Config::new(endpoint, export_interval_secs, token, patterns))
        .transpose()
        .unwrap_or_else(|e| {
            tracing::warn!("Invalid metrics config: {e:#}");

            None
        })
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

#[derive(Clone)]
struct Config {
    endpoint: Url,
    interval: Duration,
    token: SecretString,
    patterns: Vec<String>,
    /// Shortly before the token's `exp`, so the last export still carries a valid token.
    valid_until: jiff::Timestamp,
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
    mut flush_requests: mpsc::UnboundedReceiver<oneshot::Sender<()>>,
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    sessions: Arc<parking_lot::Mutex<SessionClock>>,
) {
    let mut connection = Connection {
        socket_factory,
        client: None,
    };
    let mut last_export = Instant::now();
    let mut retry_at = Instant::now();
    let export_duration = otel_instruments::metrics_export_duration();
    let uptime = otel_instruments::uptime();

    loop {
        let Some(current) = config.borrow_and_update().clone() else {
            pipeline::discard();

            if !config_changed(&mut config, &mut flush_requests).await {
                return;
            }

            last_export = Instant::now();
            continue;
        };

        if current.is_expired() {
            tracing::debug!("Metrics token expired; waiting for a new one");
            pipeline::discard();

            if !config_changed(&mut config, &mut flush_requests).await {
                return;
            }

            last_export = Instant::now();
            continue;
        }

        let deadline = (last_export + current.interval)
            .max(retry_at)
            .min(current.expiry_deadline());

        let flush = match wait_until(deadline, &mut config, &mut flush_requests).await {
            Wake::Deadline => None,
            Wake::Flush(reply) => Some(reply),
            Wake::ConfigChanged => continue,
            Wake::Closed => {
                uptime.add(sessions.lock().take_secs(), &[]);

                match export(&current, &mut connection).await {
                    Ok(Some(response)) if !response.status().is_success() => {
                        tracing::debug!(status = %response.status(), "Failed to export metrics on shutdown");
                    }
                    Ok(_) => {}
                    Err(e) => tracing::debug!("Failed to export metrics on shutdown: {e:#}"),
                }

                return;
            }
        };

        last_export = Instant::now();
        uptime.add(sessions.lock().take_secs(), &[]);

        let result = export(&current, &mut connection).await;
        drop(flush);

        let response = match result {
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

                if !config_changed(&mut config, &mut flush_requests).await {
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

/// Wall-clock time spent in sessions, including time asleep, that is not exported yet.
#[derive(Default)]
struct SessionClock {
    active: usize,
    since: Option<jiff::Timestamp>,
    pending: jiff::SignedDuration,
}

impl SessionClock {
    fn settle(&mut self) {
        let now = jiff::Timestamp::now();

        if let Some(since) = self.since.replace(now) {
            self.pending += now.duration_since(since).max(jiff::SignedDuration::ZERO);
        }
    }

    /// Takes the whole seconds spent in sessions so far.
    fn take_secs(&mut self) -> u64 {
        if self.active > 0 {
            self.settle();
        }

        let secs = self.pending.as_secs().max(0);
        self.pending -= jiff::SignedDuration::from_secs(secs);

        secs as u64
    }
}

impl Session {
    fn start(sessions: Arc<parking_lot::Mutex<SessionClock>>) -> Self {
        {
            let mut clock = sessions.lock();
            if clock.active == 0 {
                clock.since = Some(jiff::Timestamp::now());
            }
            clock.active += 1;
        }

        Self { sessions }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        let mut clock = self.sessions.lock();
        clock.settle();
        clock.active -= 1;
        if clock.active == 0 {
            clock.since = None;
        }
    }
}

enum Wake {
    Deadline,
    Flush(oneshot::Sender<()>),
    ConfigChanged,
    Closed,
}

async fn wait_until(
    deadline: Instant,
    config: &mut watch::Receiver<Option<Config>>,
    flush_requests: &mut mpsc::UnboundedReceiver<oneshot::Sender<()>>,
) -> Wake {
    let sleep = pin!(tokio::time::sleep_until(deadline.into()));
    let flush = pin!(flush_requests.recv());
    let changed = pin!(config.changed());

    match select(select(sleep, flush), changed).await {
        Either::Left((Either::Left(((), _)), _)) => Wake::Deadline,
        Either::Left((Either::Right((Some(reply), _)), _)) => Wake::Flush(reply),
        Either::Left((Either::Right((None, _)), _)) | Either::Right((Err(_), _)) => Wake::Closed,
        Either::Right((Ok(()), _)) => Wake::ConfigChanged,
    }
}

/// Waits for the config to change and answers flush requests meanwhile; `false` once the [`Exporter`] is dropped.
async fn config_changed(
    config: &mut watch::Receiver<Option<Config>>,
    flush_requests: &mut mpsc::UnboundedReceiver<oneshot::Sender<()>>,
) -> bool {
    loop {
        let changed = pin!(config.changed());
        let flush = pin!(flush_requests.recv());

        match select(changed, flush).await {
            Either::Left((result, _)) => return result.is_ok(),
            Either::Right((Some(_), _)) => continue,
            Either::Right((None, changed)) => return changed.await.is_ok(),
        }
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
