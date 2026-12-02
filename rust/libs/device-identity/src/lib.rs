//! Gets the Firezone device certificate for a device key, and presents it.
//!
//! The device sends a CSR for its key to `POST /device/certificate` on the API host and gets a
//! certificate from its account's device CA. It presents that certificate when it connects to
//! the portal on the mTLS host. The certificate in use stays in use until its replacement is
//! saved.

#![cfg_attr(test, allow(clippy::unwrap_used))]

mod certificate;
mod enroll;
mod tls;

use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, SystemTime},
};

use anyhow::{Context as _, Result};
use device_key::DeviceKey;
use futures::{FutureExt as _, future::BoxFuture};
use rustls::client::ResolvesClientCert;
use secrecy::SecretString;
use socket_factory::{SocketFactory, TcpSocket};
use url::Url;

use crate::certificate::Certificate;
use crate::enroll::Failure;
use crate::tls::CertificateSlot;

/// The certificate and the CA certificate, next to the key.
const CERTIFICATE_FILE: &str = "device-certificate.pem";

const MIN_BACKOFF: Duration = Duration::from_secs(1);
const MAX_BACKOFF: Duration = Duration::from_secs(5 * 60);

/// The device certificate of a device key.
pub struct DeviceIdentity {
    enrollment: Enrollment,
    saved: Option<Validity>,
}

/// When a device certificate expires, and when to renew it before that.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Validity {
    pub not_after: SystemTime,
    pub renew_at: SystemTime,
}

/// Why a device could not get a certificate, for a reason that retrying cannot fix.
#[derive(Debug, thiserror::Error)]
pub enum EnrollmentError {
    #[error("The portal refused the token")]
    InvalidToken,
    /// The portal refused the request, in its own words.
    #[error("{0}")]
    Rejected(String),
}

/// What a request for a certificate needs, so that it can run apart from the identity.
#[derive(Clone)]
struct Enrollment {
    key: Arc<dyn DeviceKey>,
    path: PathBuf,
    url: Url,
    token: SecretString,
    user_agent: String,
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    presented: Arc<CertificateSlot>,
}

impl DeviceIdentity {
    /// Loads the certificate that is saved in `dir` for `key`, if any.
    ///
    /// `api_url` is the portal's API URL, where the device gets its certificates.
    ///
    /// # Errors
    ///
    /// Returns an error if `api_url` does not use TLS: the certificate authenticates a TLS
    /// connection.
    pub fn new(
        key: Arc<dyn DeviceKey>,
        dir: &Path,
        api_url: &Url,
        token: SecretString,
        user_agent: String,
        socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    ) -> Result<Self> {
        let url = enroll_url(api_url)?;
        let path = dir.join(CERTIFICATE_FILE);
        let presented = Arc::new(CertificateSlot::default());

        let saved = match Certificate::load(&path) {
            Ok(Some(certificate)) if certificate.public_point == key.public_point() => {
                let validity = certificate.validity();
                presented.present(certificate.der, key.clone());

                Some(validity)
            }
            Ok(Some(_)) => {
                tracing::debug!("The saved device certificate is for another key");

                None
            }
            Ok(None) => None,
            Err(e) => {
                tracing::debug!("Failed to load the device certificate: {e:#}");

                None
            }
        };

        Ok(Self {
            enrollment: Enrollment {
                key,
                path,
                url,
                token,
                user_agent,
                socket_factory,
                presented,
            },
            saved,
        })
    }

    /// The certificate to present to the portal, which [`DeviceIdentity::request`] replaces.
    pub fn client_certificate(&self) -> Arc<dyn ResolvesClientCert> {
        self.enrollment.presented.clone()
    }

    /// Returns the validity of the certificate that was saved for the key, if any.
    pub fn saved(&self) -> Option<Validity> {
        self.saved
    }

    /// Gets a new certificate from the portal, saves it and presents it from the next handshake
    /// on.
    ///
    /// Transient failures are retried with backoff, so this only fails for a reason that
    /// retrying cannot fix.
    pub fn request(&self) -> BoxFuture<'static, Result<Validity, EnrollmentError>> {
        let enrollment = self.enrollment.clone();

        async move { enrollment.run().await }.boxed()
    }
}

impl Enrollment {
    async fn run(self) -> Result<Validity, EnrollmentError> {
        let mut backoff = MIN_BACKOFF;

        loop {
            let (error, retry_after) = match self.once().await {
                Ok(validity) => return Ok(validity),
                Err(Failure::Permanent(e)) => return Err(e),
                Err(Failure::Transient { error, retry_after }) => (error, retry_after),
            };

            let delay = backoff
                .mul_f64(0.5 + rand::random::<f64>())
                .max(retry_after.unwrap_or_default());
            backoff = (backoff * 2).min(MAX_BACKOFF);

            tracing::debug!(?delay, "Failed to get a device certificate: {error:#}");

            tokio::time::sleep(delay).await;
        }
    }

    async fn once(&self) -> Result<Validity, Failure> {
        let csr = certificate::csr(self.key.as_ref())?;
        let issued = enroll::request(
            &self.url,
            &self.token,
            &self.user_agent,
            &csr,
            self.socket_factory.clone(),
        )
        .await?;

        let certificate = Certificate::from_pem(&issued.certificate)?;
        if certificate.public_point != self.key.public_point() {
            return Err(anyhow::anyhow!("The portal certified another key").into());
        }

        certificate::save(&self.path, &issued.certificate, &issued.ca_certificate)?;

        let validity = certificate.validity();
        self.presented.present(certificate.der, self.key.clone());

        tracing::info!(
            expires_in = ?validity.not_after.duration_since(SystemTime::now()).unwrap_or_default(),
            "Got a device certificate"
        );

        Ok(validity)
    }
}

/// `POST /device/certificate` on the API host, over HTTPS.
fn enroll_url(api_url: &Url) -> Result<Url> {
    let mut url = api_url.clone();

    match url.scheme() {
        "https" => {}
        "wss" => {}
        other => anyhow::bail!("A device certificate needs TLS, but the API URL uses `{other}`"),
    }
    url.set_scheme("https")
        .map_err(|()| anyhow::anyhow!("Failed to use HTTPS for the API URL"))
        .context("Failed to build the enrollment URL")?;
    url.set_query(None);
    url.set_path("/device/certificate");

    Ok(url)
}

#[cfg(test)]
mod tests {
    use base64::Engine as _;
    use device_key::KeyKind;
    use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _};

    use super::*;

    #[test]
    fn enroll_url_is_on_the_api_host_over_https() {
        let url = enroll_url(&"wss://api.firezone.dev/".parse().unwrap()).unwrap();

        assert_eq!(url.as_str(), "https://api.firezone.dev/device/certificate");
    }

    #[test]
    fn enroll_url_needs_tls() {
        let result = enroll_url(&"ws://localhost:8081/".parse().unwrap());

        assert!(result.is_err());
    }

    #[test]
    fn csr_is_signed_by_the_device_key() {
        let key = TestKey::new();

        let der = certificate::csr(&key).unwrap();

        let (_, csr) = <x509_parser::certification_request::X509CertificationRequest as x509_parser::prelude::FromDer<_>>::from_der(&der)
            .unwrap();
        let info = csr.certification_request_info;
        assert_eq!(
            info.subject_pki.subject_public_key.data.as_ref(),
            key.public_point()
        );
        ring::signature::UnparsedPublicKey::new(
            &ring::signature::ECDSA_P256_SHA256_ASN1,
            key.public_point(),
        )
        .verify(info.raw, csr.signature_value.data.as_ref())
        .unwrap();
    }

    #[test]
    fn renewal_is_between_55_and_70_percent_of_the_lifetime() {
        let not_before = SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
        let lifetime = Duration::from_secs(90 * 24 * 60 * 60);
        let certificate = Certificate {
            der: Vec::new().into(),
            public_point: Vec::new(),
            not_before,
            not_after: not_before + lifetime,
        };

        for _ in 0..100 {
            let elapsed = certificate
                .validity()
                .renew_at
                .duration_since(not_before)
                .unwrap();

            assert!(elapsed >= lifetime.mul_f64(0.55));
            assert!(elapsed <= lifetime.mul_f64(0.70));
        }
    }

    #[test]
    fn presents_the_certificate_saved_for_the_key() {
        let key = Arc::new(TestKey::new());
        let dir = tempfile::tempdir().unwrap();
        save_certificate_for(&key, dir.path());

        let identity = new_identity(key, dir.path());

        assert!(identity.saved().is_some());
        assert!(identity.client_certificate().has_certs());
    }

    #[test]
    fn presents_nothing_for_a_certificate_of_another_key() {
        let dir = tempfile::tempdir().unwrap();
        save_certificate_for(&TestKey::new(), dir.path());

        let identity = new_identity(Arc::new(TestKey::new()), dir.path());

        assert!(identity.saved().is_none());
        assert!(!identity.client_certificate().has_certs());
    }

    fn new_identity(key: Arc<TestKey>, dir: &Path) -> DeviceIdentity {
        DeviceIdentity::new(
            key,
            dir,
            &"wss://api.firezone.dev/".parse().unwrap(),
            SecretString::from("token"),
            "test".to_owned(),
            Arc::new(socket_factory::tcp),
        )
        .unwrap()
    }

    fn save_certificate_for(key: &TestKey, dir: &Path) {
        let key_pair = rcgen::KeyPair::try_from(key.pkcs8.as_slice()).unwrap();
        let issued = rcgen::CertificateParams::default()
            .self_signed(&key_pair)
            .unwrap();
        let pem = format!(
            "-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n",
            base64::engine::general_purpose::STANDARD.encode(issued.der())
        );

        certificate::save(&dir.join(CERTIFICATE_FILE), &pem, &pem).unwrap();
    }

    #[derive(Debug)]
    struct TestKey {
        key_pair: EcdsaKeyPair,
        pkcs8: Vec<u8>,
    }

    impl TestKey {
        fn new() -> Self {
            let rng = ring::rand::SystemRandom::new();
            let pkcs8 =
                EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
            let key_pair =
                EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8.as_ref(), &rng)
                    .unwrap();

            Self {
                key_pair,
                pkcs8: pkcs8.as_ref().to_vec(),
            }
        }
    }

    impl DeviceKey for TestKey {
        fn kind(&self) -> KeyKind {
            KeyKind::Software
        }

        fn public_point(&self) -> &[u8] {
            self.key_pair.public_key().as_ref()
        }

        fn sign(&self, message: &[u8]) -> Result<Vec<u8>> {
            let signature = self
                .key_pair
                .sign(&ring::rand::SystemRandom::new(), message)
                .map_err(|_| anyhow::anyhow!("ring failed to sign"))?;

            Ok(signature.as_ref().to_vec())
        }
    }
}
