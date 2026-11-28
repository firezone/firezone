//! Gets and renews the Firezone device certificate for a device key.
//!
//! The device sends a CSR for its key to `POST /device/certificate` on the API host and gets a
//! certificate from its account's device CA. It presents that certificate when it connects to
//! the portal on the mTLS host. A new certificate is requested:
//!
//! - when there is no valid certificate,
//! - when the portal refused the certificate (the device was deleted, the CA was rotated, or the certificate expired),
//! - at a random point between 55% and 70% of the lifetime, for renewal.
//!
//! The certificate in use stays in use until its replacement is saved.

#![cfg_attr(test, allow(clippy::unwrap_used))]

mod certificate;
mod enroll;

use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex, PoisonError},
    time::{Duration, SystemTime},
};

use anyhow::{Context as _, Result};
use futures::{FutureExt as _, future::BoxFuture};
use portal_socket::{DeviceCertificate, EnrollmentError};
use secrecy::SecretString;
use socket_factory::{SocketFactory, TcpSocket};
use url::Url;
use x509_credential::{ClientCertificate, DeviceKey};

use crate::certificate::Certificate;
use crate::enroll::Failure;

/// The certificate and the CA certificate, next to the key.
const CERTIFICATE_FILE: &str = "device-certificate.pem";

const MIN_BACKOFF: Duration = Duration::from_secs(1);
const MAX_BACKOFF: Duration = Duration::from_secs(5 * 60);

/// The device certificate of a device key.
///
/// Clones share the same certificate.
#[derive(Clone)]
pub struct DeviceIdentity(Arc<Inner>);

struct Inner {
    key: Arc<dyn DeviceKey>,
    path: PathBuf,
    enroll_url: Url,
    token: SecretString,
    user_agent: String,
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,

    presented: ClientCertificate,
    validity: Mutex<Option<Validity>>,
    /// One request at a time: the connect path and the background renewal may both ask.
    enrolling: tokio::sync::Mutex<()>,
}

#[derive(Debug, Clone, Copy)]
struct Validity {
    not_after: SystemTime,
    renew_at: SystemTime,
}

impl DeviceIdentity {
    /// Loads the certificate that is saved in `dir` for `key`, if any.
    ///
    /// `api_url` is the portal's API URL, where the device gets its certificates.
    ///
    /// # Errors
    ///
    /// Returns an error if `api_url` does not use TLS: the certificate authenticates a TLS connection.
    pub fn new(
        key: Arc<dyn DeviceKey>,
        dir: &Path,
        api_url: &Url,
        token: SecretString,
        user_agent: String,
        socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    ) -> Result<Self> {
        let enroll_url = enroll_url(api_url)?;
        let path = dir.join(CERTIFICATE_FILE);
        let presented = ClientCertificate::pending();
        let mut validity = None;

        match Certificate::load(&path) {
            Ok(Some(certificate)) if certificate.public_point == key.public_point() => {
                validity = Some(Validity {
                    not_after: certificate.not_after,
                    renew_at: certificate.renew_at(),
                });
                presented
                    .replace(vec![certificate.der], key.clone())
                    .context("Failed to present the device certificate")?;
            }
            Ok(Some(_)) => tracing::debug!("The saved device certificate is for another key"),
            Ok(None) => {}
            Err(e) => tracing::debug!("Failed to load the device certificate: {e:#}"),
        }

        Ok(Self(Arc::new(Inner {
            key,
            path,
            enroll_url,
            token,
            user_agent,
            socket_factory,
            presented,
            validity: Mutex::new(validity),
            enrolling: tokio::sync::Mutex::new(()),
        })))
    }

    /// The certificate to present to the portal, which this identity keeps current.
    pub fn client_certificate(&self) -> ClientCertificate {
        self.0.presented.clone()
    }
}

impl DeviceCertificate for DeviceIdentity {
    fn ensure_valid(&self, refused: bool) -> BoxFuture<'static, Result<(), EnrollmentError>> {
        let inner = self.0.clone();

        async move { inner.ensure_valid(refused).await }.boxed()
    }

    fn renew_at(&self) -> Option<SystemTime> {
        self.0.validity().map(|validity| validity.renew_at)
    }

    fn renew(&self) -> BoxFuture<'static, Result<(), EnrollmentError>> {
        let inner = self.0.clone();

        async move { inner.renew().await }.boxed()
    }
}

impl Inner {
    async fn ensure_valid(&self, refused: bool) -> Result<(), EnrollmentError> {
        let _guard = self.enrolling.lock().await;

        if refused {
            tracing::info!("The portal refused the device certificate");
        } else if self
            .validity()
            .is_some_and(|validity| SystemTime::now() < validity.not_after)
        {
            return Ok(());
        }

        self.enroll().await
    }

    async fn renew(&self) -> Result<(), EnrollmentError> {
        let _guard = self.enrolling.lock().await;

        if self
            .validity()
            .is_some_and(|validity| SystemTime::now() < validity.renew_at)
        {
            return Ok(());
        }

        self.enroll().await
    }

    /// Requests certificates until one is saved, backing off exponentially with jitter.
    async fn enroll(&self) -> Result<(), EnrollmentError> {
        let mut backoff = MIN_BACKOFF;

        loop {
            let (error, retry_after) = match self.enroll_once().await {
                Ok(()) => return Ok(()),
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

    async fn enroll_once(&self) -> Result<(), Failure> {
        let csr = certificate::csr(self.key.as_ref())?;
        let issued = enroll::request(
            &self.enroll_url,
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

        let validity = Validity {
            not_after: certificate.not_after,
            renew_at: certificate.renew_at(),
        };
        self.presented
            .replace(vec![certificate.der], self.key.clone())
            .map_err(anyhow::Error::from)?;
        *self.validity.lock().unwrap_or_else(PoisonError::into_inner) = Some(validity);

        tracing::info!(
            expires_in = ?validity.not_after.duration_since(SystemTime::now()).unwrap_or_default(),
            "Got a device certificate"
        );

        Ok(())
    }

    fn validity(&self) -> Option<Validity> {
        *self.validity.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// `POST /device/certificate` on the API host, over HTTPS.
fn enroll_url(api_url: &Url) -> Result<Url> {
    let mut url = api_url.clone();

    match url.scheme() {
        "https" | "wss" => {}
        other => anyhow::bail!("A device certificate needs TLS, but the API URL uses `{other}`"),
    }
    url.set_scheme("https")
        .map_err(|()| anyhow::anyhow!("Failed to use HTTPS for the API URL"))?;
    url.set_query(None);
    url.set_path("/device/certificate");

    Ok(url)
}

#[cfg(test)]
mod tests {
    use base64::Engine as _;
    use rustls::SignatureScheme;
    use x509_credential::{KeyKind, PrivateKey, SigningError};

    use super::*;

    #[test]
    fn enroll_url_is_on_the_api_host_over_https() {
        let url = enroll_url(&"wss://api.firezone.dev/".parse().unwrap()).unwrap();

        assert_eq!(url.as_str(), "https://api.firezone.dev/device/certificate");
        assert!(enroll_url(&"ws://localhost:8081/".parse().unwrap()).is_err());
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
            let elapsed = certificate.renew_at().duration_since(not_before).unwrap();

            assert!(elapsed >= lifetime.mul_f64(0.55));
            assert!(elapsed <= lifetime.mul_f64(0.70));
        }
    }

    #[test]
    fn a_saved_certificate_loads_back() {
        let key_pair = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256).unwrap();
        let issued = rcgen::CertificateParams::default()
            .self_signed(&key_pair)
            .unwrap();
        let pem = format!(
            "-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n",
            base64::engine::general_purpose::STANDARD.encode(issued.der())
        );
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(CERTIFICATE_FILE);

        certificate::save(&path, &pem, &pem).unwrap();
        let loaded = Certificate::load(&path).unwrap().unwrap();

        assert_eq!(loaded.der.as_ref(), issued.der().as_ref());
        assert_eq!(loaded.public_point, key_pair.public_key_raw());
    }

    #[derive(Debug)]
    struct TestKey {
        key_pair: ring::signature::EcdsaKeyPair,
    }

    impl TestKey {
        fn new() -> Self {
            use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair};

            let rng = ring::rand::SystemRandom::new();
            let pkcs8 =
                EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
            let key_pair =
                EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8.as_ref(), &rng)
                    .unwrap();

            Self { key_pair }
        }
    }

    impl PrivateKey for TestKey {
        fn supported_schemes(&self) -> Vec<SignatureScheme> {
            vec![SignatureScheme::ECDSA_NISTP256_SHA256]
        }

        fn algorithm(&self) -> rustls::SignatureAlgorithm {
            rustls::SignatureAlgorithm::ECDSA
        }

        fn sign(&self, _: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError> {
            let signature = self
                .key_pair
                .sign(&ring::rand::SystemRandom::new(), message)
                .map_err(|_| SigningError::Keystore("ring failed to sign".to_owned()))?;

            Ok(signature.as_ref().to_vec())
        }
    }

    impl DeviceKey for TestKey {
        fn kind(&self) -> KeyKind {
            KeyKind::Software
        }

        fn public_point(&self) -> &[u8] {
            ring::signature::KeyPair::public_key(&self.key_pair).as_ref()
        }
    }
}
