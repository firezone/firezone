use std::{
    collections::VecDeque,
    sync::{Arc, LazyLock},
    time::Duration,
};

use ::sentry::transports::{RateLimiter, TokioTransportThread, TokioTransportThreadOptions};
use anyhow::Result;
use bytes::Bytes;
use http::{Method, Request, Response, StatusCode, header};
use parking_lot::Mutex;

use crate::ingest;

// Re-export the Sentry SDK so the rest of the crate can reach it through this module.
pub(crate) use ::sentry::*;

pub(crate) const INGEST_HOST: &str = "sentry.firezone.dev";

static CLIENT: LazyLock<ingest::Client> = LazyLock::new(|| ingest::Client::new(INGEST_HOST));

/// How many envelopes we hold on to while Sentry is unreachable, e.g. while the network is down.
const MAX_PENDING_ENVELOPES: usize = 100;

/// Drops the current connection so the next request reconnects.
pub(crate) fn reset_client() {
    CLIENT.reset();
}

pub(crate) fn warmup_connection() {
    ingest::RUNTIME.spawn(CLIENT.connect());
}

/// Builds the Sentry [`ClientOptions`] with our [`Factory`] transport and starts the SDK.
pub(crate) fn init_sdk_client(
    dsn: String,
    environment: &'static str,
    release: &str,
) -> ClientInitGuard {
    let guard = init((
        dsn,
        ClientOptions::new()
            .environment(environment)
            // We can't get the release number ourselves because we don't know if we're embedded in a GUI Client or a Headless Client.
            .release(release.to_owned())
            .max_breadcrumbs(500)
            .before_send({
                let rate_limit = crate::event_rate_limiter(Duration::from_secs(60 * 5));
                move |event| {
                    let event = rate_limit(event)?;
                    let event = crate::insert_feature_flags_into_event(event);

                    Some(event)
                }
            })
            .before_send_log(|log| {
                let log = crate::insert_user_attributes_into_log(log);
                let log = crate::append_tracing_fields_to_message(log);

                Some(log)
            })
            .transport(Factory),
    ));

    // `init` binds the client to the calling thread's hub, which coincides with
    // `Hub::main()` only on the first thread that ever used Sentry. This crate
    // reads and configures `Hub::main()` throughout, so bind the client there
    // explicitly to keep this function thread-agnostic; mobile clients call it
    // from arbitrary dispatcher threads.
    Hub::main().bind_client(Hub::current().client());

    guard
}

/// Creates [`SentryTransport`]s for the Sentry SDK.
#[derive(Clone)]
struct Factory;

impl TransportFactory for Factory {
    fn create_transport(&self, options: &ClientOptions) -> Arc<dyn Transport> {
        Arc::new(SentryTransport::new(options))
    }
}

/// A Sentry [`Transport`] that sends envelopes through our [`ingest::Client`].
///
/// Sending and rate-limiting are driven by sentry's own [`TokioTransportThread`],
/// so the queueing, back-pressure and rate-limit handling are identical to the
/// reqwest-based transport; only the HTTP send is swapped for our loop-free,
/// self-healing [`ingest::Client`].
///
/// Envelopes that fail to send are kept, up to [`MAX_PENDING_ENVELOPES`], and sent
/// in order ahead of the next envelope.
struct SentryTransport {
    thread: TokioTransportThread,
}

impl SentryTransport {
    fn new(options: &ClientOptions) -> Self {
        let dsn = options
            .dsn
            .as_ref()
            .expect("Sentry DSN to be set when starting telemetry");
        let auth = dsn.to_auth(Some(&options.user_agent)).to_string();
        let url = dsn.envelope_api_url().to_string();

        // Only accessed from the transport thread, one envelope at a time.
        let pending = Arc::new(Mutex::new(VecDeque::<Bytes>::new()));

        let thread = TokioTransportThreadOptions::new(move |envelope, mut rate_limiter| {
            let body = serialize(&envelope);
            let url = url.clone();
            let auth = auth.clone();
            let pending = pending.clone();

            async move {
                match body {
                    Ok(body) => push_bounded(&mut pending.lock(), body),
                    Err(e) => tracing::debug!("Failed to serialize Sentry envelope: {e:#}"),
                }

                loop {
                    let Some(body) = pending.lock().front().cloned() else {
                        break;
                    };

                    let request = match build_request(&url, &auth, body) {
                        Ok(request) => request,
                        Err(e) => {
                            tracing::debug!("Failed to build Sentry request: {e:#}");
                            pending.lock().pop_front();
                            continue;
                        }
                    };

                    match CLIENT.send_request(request).await {
                        Ok(response) => {
                            pending.lock().pop_front();
                            update_rate_limits(&mut rate_limiter, &response);

                            if response.status() == StatusCode::TOO_MANY_REQUESTS {
                                break;
                            }
                        }
                        Err(e) => {
                            tracing::debug!(
                                pending = pending.lock().len(),
                                "Failed to send envelope to Sentry: {e:#}"
                            );
                            break;
                        }
                    }
                }

                rate_limiter
            }
        })
        .spawn_thread();

        Self { thread }
    }
}

impl Transport for SentryTransport {
    fn send_envelope(&self, envelope: Envelope) {
        self.thread.send(envelope);
    }

    fn flush(&self, timeout: Duration) -> bool {
        self.thread.flush(timeout)
    }

    fn shutdown(&self, timeout: Duration) -> bool {
        self.flush(timeout)
    }
}

fn serialize(envelope: &Envelope) -> Result<Bytes> {
    let mut body = Vec::new();
    envelope.to_writer(&mut body)?;

    Ok(Bytes::from(body))
}

fn build_request(url: &str, auth: &str, body: Bytes) -> Result<Request<Bytes>> {
    let request = Request::builder()
        .method(Method::POST)
        .uri(url)
        .header("X-Sentry-Auth", auth)
        .body(body)?;

    Ok(request)
}

/// Appends `body`, dropping the oldest envelopes beyond [`MAX_PENDING_ENVELOPES`].
fn push_bounded(pending: &mut VecDeque<Bytes>, body: Bytes) {
    pending.push_back(body);

    while pending.len() > MAX_PENDING_ENVELOPES {
        pending.pop_front();
    }
}

fn update_rate_limits(rate_limiter: &mut RateLimiter, response: &Response<Bytes>) {
    let headers = response.headers();

    if let Some(value) = headers
        .get("x-sentry-rate-limits")
        .and_then(|value| value.to_str().ok())
    {
        rate_limiter.update_from_sentry_header(value);
    } else if let Some(value) = headers
        .get(header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
    {
        rate_limiter.update_from_retry_after(value);
    } else if response.status() == StatusCode::TOO_MANY_REQUESTS {
        rate_limiter.update_from_429();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn push_bounded_drops_oldest() {
        let mut pending = VecDeque::new();

        for i in 0..MAX_PENDING_ENVELOPES + 2 {
            push_bounded(&mut pending, Bytes::from(i.to_string()));
        }

        assert_eq!(pending.len(), MAX_PENDING_ENVELOPES);
        assert_eq!(pending.front().unwrap(), &Bytes::from("2"));
        assert_eq!(
            pending.back().unwrap(),
            &Bytes::from((MAX_PENDING_ENVELOPES + 1).to_string())
        );
    }
}
