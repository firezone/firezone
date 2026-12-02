//! Assembling the TLS configuration for the portal connection.
//!
//! Only a connection that presents a client certificate needs one built here; without a certificate `tokio-tungstenite` builds an equivalent configuration itself.
//! Keeping the assembly in this crate is what stops a client certificate from also deciding how the portal is verified.

use std::sync::Arc;

use x509_credential::ClientCertificate;

/// The client authentication to offer during a portal TLS handshake.
pub struct ClientTlsAuth {
    managed: Option<Arc<rustls::ClientConfig>>,
}

impl ClientTlsAuth {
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
        let managed = managed.map(build_client_config).transpose()?;

        Ok(Self { managed })
    }

    /// Returns the rustls configuration for the current client certificate.
    pub(super) fn client_config(&self) -> Option<Arc<rustls::ClientConfig>> {
        self.managed.clone()
    }
}

#[derive(Debug, thiserror::Error)]
#[error("Failed to build the portal TLS configuration")]
pub struct BuildTlsConfigError(#[from] rustls::Error);

fn build_client_config(
    certificate: &ClientCertificate,
) -> Result<Arc<rustls::ClientConfig>, BuildTlsConfigError> {
    let config = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()?
    .with_root_certificates(root_store())
    .with_client_cert_resolver(certificate.resolver());

    Ok(Arc::new(config))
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
    fn with_certificate_returns_tls_configuration() {
        let auth = ClientTlsAuth::new(Some(&certificate())).unwrap();

        assert!(
            auth.client_config()
                .unwrap()
                .client_auth_cert_resolver
                .has_certs()
        );
    }

    #[test]
    fn without_certificate_has_no_tls_configuration() {
        assert!(ClientTlsAuth::none().client_config().is_none());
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
