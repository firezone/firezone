//! `POST /device/certificate` on the API host.

use std::{sync::Arc, time::Duration};

use anyhow::{Context as _, anyhow};
use base64::Engine as _;
use bytes::Bytes;
use http::{StatusCode, header};
use http_client::{HttpClient, TlsConfig};
use secrecy::{ExposeSecret as _, SecretString};
use socket_factory::{SocketFactory, TcpSocket};
use url::Url;

use client_tls_identity::IssueError;

/// The certificates the portal issued, PEM encoded.
#[derive(Debug, serde::Deserialize)]
pub(crate) struct Issued {
    pub(crate) certificate: String,
    pub(crate) ca_certificate: String,
}

#[derive(Debug)]
pub(crate) enum Failure {
    /// Retrying cannot help.
    Permanent(IssueError),
    /// Try again, not before `retry_after` if the portal said so.
    Transient {
        error: anyhow::Error,
        retry_after: Option<Duration>,
    },
}

impl From<anyhow::Error> for Failure {
    fn from(error: anyhow::Error) -> Self {
        Failure::Transient {
            error,
            retry_after: None,
        }
    }
}

#[derive(Debug, Default, serde::Deserialize)]
struct Problem {
    detail: Option<String>,
}

/// Sends the CSR and returns the issued certificates.
///
/// The connection bypasses the tunnel, as the device may renew while connected.
pub(crate) async fn request(
    url: &Url,
    token: &SecretString,
    user_agent: &str,
    csr: &[u8],
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
) -> Result<Issued, Failure> {
    let host = url
        .host_str()
        .context("The API URL has no host")?
        .to_owned();
    let port = url.port_or_known_default().unwrap_or(443);

    let addresses = tunnel_bypass_resolver::resolve(&host).await?;
    let client = HttpClient::new(host, port, addresses, tls_config(), socket_factory)
        .await
        .context("Failed to connect to the API host")?;

    let body = serde_json::to_vec(&serde_json::json!({
        "csr": base64::engine::general_purpose::STANDARD.encode(csr),
    }))
    .context("Failed to serialize the request")?;
    let token = token.expose_secret().replace(char::is_whitespace, "");
    let request = http::Request::post(url.as_str())
        .header(header::AUTHORIZATION, format!("Bearer {token}"))
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::USER_AGENT, user_agent)
        .body(Bytes::from(body))
        .context("Failed to build the request")?;

    let response = client.send_request(request)?.await?;

    let issued = match response.status() {
        StatusCode::OK => serde_json::from_slice(response.body())
            .context("Failed to parse the issued certificates")?,
        StatusCode::UNAUTHORIZED => {
            return Err(Failure::Permanent(IssueError::InvalidToken));
        }
        StatusCode::BAD_REQUEST => {
            let problem = serde_json::from_slice::<Problem>(response.body()).unwrap_or_default();

            return Err(Failure::Permanent(IssueError::Rejected(
                problem
                    .detail
                    .unwrap_or_else(|| "The portal refused the request".to_owned()),
            )));
        }
        status => {
            return Err(Failure::Transient {
                error: anyhow!("The portal answered {status}"),
                retry_after: retry_after(&response),
            });
        }
    };

    Ok(issued)
}

#[cfg(not(system_certs))]
fn tls_config() -> TlsConfig {
    TlsConfig::webpki_roots()
}

#[cfg(system_certs)]
fn tls_config() -> TlsConfig {
    static CONFIG: std::sync::LazyLock<TlsConfig> = std::sync::LazyLock::new(|| {
        let native = rustls_native_certs::load_native_certs();
        for error in &native.errors {
            tracing::warn!("Failed to load a native root certificate: {error}");
        }

        let mut roots = rustls::RootCertStore::empty();
        roots.add_parsable_certificates(native.certs);

        TlsConfig::new(roots)
    });

    CONFIG.clone()
}

fn retry_after(response: &http::Response<Bytes>) -> Option<Duration> {
    let seconds = response
        .headers()
        .get(header::RETRY_AFTER)?
        .to_str()
        .ok()?
        .trim()
        .parse()
        .ok()?;

    Some(Duration::from_secs(seconds))
}
