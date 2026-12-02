#![cfg_attr(test, allow(clippy::unwrap_used))]

use std::sync::Arc;

use url::Url;
use x509_credential::ClientCertificate;

/// The client authentication to offer during a portal TLS handshake.
pub struct PortalClientTlsAuth {
    managed: Option<ClientTls>,
}

impl PortalClientTlsAuth {
    /// Prepares portal connections without a client certificate.
    pub fn none() -> Self {
        Self { managed: None }
    }

    /// Builds TLS authentication from the managed certificate, if one is available.
    ///
    /// # Errors
    ///
    /// Returns an error if the crypto provider does not support the default protocol versions.
    pub fn new(managed: Option<&ClientCertificate>) -> Result<Self, BuildTlsConfigError> {
        let managed = managed.map(ClientTls::new).transpose()?;

        Ok(Self { managed })
    }

    /// Returns the current client authentication, if configured.
    pub fn current(&self) -> Option<&ClientTls> {
        self.managed.as_ref()
    }

    /// Returns the dial URL and rustls configuration for the current credential.
    ///
    /// # Errors
    ///
    /// Returns an error if the endpoint cannot present the client certificate.
    pub fn dial_config(&self, url: Url) -> Result<(Url, Option<Arc<rustls::ClientConfig>>), Error> {
        let Some(tls) = self.current() else {
            return Ok((url, None));
        };

        Ok((tls.dial_url(&url)?, Some(tls.client_config())))
    }
}

/// TLS configuration that presents a client certificate.
pub struct ClientTls(Arc<rustls::ClientConfig>);

impl ClientTls {
    /// Selects the TLS endpoint for the current credential.
    ///
    /// Hosted portals request a client certificate on a separate host. A self-hosted URL
    /// already points to the endpoint that should request the certificate.
    ///
    /// # Errors
    ///
    /// Returns an error if the URL does not use TLS or its host cannot be changed.
    pub fn dial_url(&self, url: &Url) -> Result<Url, Error> {
        require_tls(url)?;

        let mut endpoint = url.clone();
        let host = match url.host_str() {
            Some("api.firez.one") => "mtls.firez.one",
            Some("api.firezone.dev") => "mtls.firezone.dev",
            Some("eu.api.firezone.dev") => "eu.mtls.firezone.dev",
            _ => return Ok(endpoint),
        };
        endpoint
            .set_host(Some(host))
            .map_err(|_| Error::InvalidMtlsHost(host.to_owned()))?;

        Ok(endpoint)
    }

    /// Returns the rustls configuration that presents this credential.
    fn client_config(&self) -> Arc<rustls::ClientConfig> {
        self.0.clone()
    }

    fn new(certificate: &ClientCertificate) -> Result<Self, rustls::Error> {
        let config = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_root_certificates(root_store())
        .with_client_cert_resolver(certificate.resolver());

        Ok(Self(Arc::new(config)))
    }
}

#[derive(Debug, thiserror::Error)]
#[error("Failed to build the portal TLS configuration")]
pub struct BuildTlsConfigError(#[from] rustls::Error);

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("scheme `{0}` cannot present a client certificate; use https or wss")]
    InsecureUrl(String),
    #[error("`{0}` is not a valid hostname")]
    InvalidMtlsHost(String),
}

fn require_tls(url: &Url) -> Result<(), Error> {
    match url.scheme() {
        "https" | "wss" => Ok(()),
        scheme => Err(Error::InsecureUrl(scheme.to_owned())),
    }
}

/// The roots bundled with the binary.
#[cfg(not(system_certs))]
fn root_store() -> rustls::RootCertStore {
    rustls::RootCertStore {
        roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
    }
}

/// The roots the platform trusts.
#[cfg(system_certs)]
fn root_store() -> rustls::RootCertStore {
    let native = rustls_native_certs::load_native_certs();

    for error in &native.errors {
        tracing::warn!("Failed to load a native root certificate: {error}");
    }

    let mut store = rustls::RootCertStore::empty();
    let (added, ignored) = store.add_parsable_certificates(native.certs);

    tracing::debug!(%added, %ignored, "Loaded native root certificates");

    store
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn with_certificate_rejects_plaintext_url() {
        let auth = PortalClientTlsAuth::new(Some(&certificate())).unwrap();

        for url in ["http://api.firez.one", "ws://api.firez.one"] {
            let url = Url::parse(url).unwrap();

            assert!(matches!(auth.dial_config(url), Err(Error::InsecureUrl(_))));
        }
    }

    #[test]
    fn without_certificate_allows_plaintext_url() {
        let (url, _config) = configure("http://localhost:8081", None);

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("localhost", 8081)
        );
    }

    #[test]
    fn with_certificate_uses_a_copy_of_the_api_url() {
        let auth = PortalClientTlsAuth::new(Some(&certificate())).unwrap();
        let tls = auth.current().unwrap();
        let api_url = Url::parse("wss://api.firez.one:444/client/v5/websocket?key=value").unwrap();

        let dial_url = tls.dial_url(&api_url).unwrap();

        assert_eq!(api_url.host_str(), Some("api.firez.one"));
        assert_eq!(
            dial_url.as_str(),
            "wss://mtls.firez.one:444/client/v5/websocket?key=value"
        );
    }

    #[test]
    fn with_certificate_uses_mtls_staging_api_host() {
        let (url, _config) = configure("wss://api.firezone.dev", Some(certificate()));

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("mtls.firezone.dev", 443)
        );
    }

    #[test]
    fn with_certificate_uses_mtls_eu_api_host() {
        let (url, _config) = configure("wss://eu.api.firezone.dev", Some(certificate()));

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("eu.mtls.firezone.dev", 443)
        );
    }

    #[test]
    fn with_certificate_keeps_self_hosted_portal() {
        let (url, config) = configure("wss://portal.example.com", Some(certificate()));

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("portal.example.com", 443)
        );
        assert!(config.is_some());
    }

    #[test]
    fn without_certificate_keeps_self_hosted_portal() {
        let (url, config) = configure("wss://portal.example.com", None);

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("portal.example.com", 443)
        );
        assert!(config.is_none());
    }

    #[test]
    fn without_certificate_keeps_api_host() {
        let (url, config) = configure("wss://api.firezone.dev", None);

        assert_eq!(
            (
                url.host_str().unwrap(),
                url.port_or_known_default().unwrap()
            ),
            ("api.firezone.dev", 443)
        );
        assert!(config.is_none());
    }

    fn configure(
        url: &str,
        certificate: Option<ClientCertificate>,
    ) -> (Url, Option<Arc<rustls::ClientConfig>>) {
        let url = Url::parse(url).unwrap();
        let auth = PortalClientTlsAuth::new(certificate.as_ref()).unwrap();
        auth.dial_config(url).unwrap()
    }

    fn certificate() -> ClientCertificate {
        ClientCertificate::new(
            vec![rustls::pki_types::CertificateDer::from(vec![1, 2, 3])],
            Arc::new(StubKey),
        )
        .expect("a single-element chain should be accepted")
    }

    #[derive(Debug)]
    struct StubKey;

    impl x509_credential::PrivateKey for StubKey {
        fn supported_schemes(&self) -> Vec<rustls::SignatureScheme> {
            vec![rustls::SignatureScheme::ECDSA_NISTP256_SHA256]
        }

        fn algorithm(&self) -> rustls::SignatureAlgorithm {
            rustls::SignatureAlgorithm::ECDSA
        }

        fn sign(
            &self,
            _: rustls::SignatureScheme,
            _: &[u8],
        ) -> Result<Vec<u8>, x509_credential::SigningError> {
            unimplemented!("these tests never complete a handshake")
        }
    }
}
