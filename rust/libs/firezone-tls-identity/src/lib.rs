//! Gets the Firezone device certificate for a device key, and renews it.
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
    pin::Pin,
    sync::Arc,
    task::{Context, Poll},
    time::Duration,
};

use anyhow::Result;
use client_tls_identity::{ClientTlsIdentity, IdentitySource, IssueError};
use device_key::DeviceKey;
use futures::{FutureExt as _, future::BoxFuture};
use jiff::Timestamp;
use secrecy::SecretString;
use socket_factory::{SocketFactory, TcpSocket};
use url::Url;

use crate::certificate::Certificate;
use crate::enroll::Failure;

/// The certificate and the CA certificate, next to the key.
const CERTIFICATE_FILE: &str = "device-certificate.pem";

const MIN_BACKOFF: Duration = Duration::from_secs(1);
const MAX_BACKOFF: Duration = Duration::from_secs(5 * 60);

/// Enrolls a device key for a device certificate and renews the certificate before it expires.
pub struct FirezoneTlsEnrollment {
    enroller: Enroller,
    saved: Option<EnrolledCertificate>,
    renewal: Renewal,
}

struct EnrolledCertificate {
    certificate: ClientTlsIdentity,
    validity: Validity,
}

enum Renewal {
    Idle,
    Waiting(Pin<Box<tokio::time::Sleep>>),
    Requesting(BoxFuture<'static, Result<EnrolledCertificate, IssueError>>),
}

/// When a device certificate expires, and when to renew it before that.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Validity {
    not_after: Timestamp,
    renew_at: Timestamp,
}

/// What a request for a certificate needs, so that it can run apart from the [`FirezoneTlsEnrollment`].
#[derive(Clone)]
struct Enroller {
    key: Arc<dyn DeviceKey>,
    path: PathBuf,
    url: Url,
    token: SecretString,
    user_agent: String,
    socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
}

impl FirezoneTlsEnrollment {
    /// Starts from the certificate that is saved in `dir` for `key`, if any.
    ///
    /// `api_url` is the portal's API URL, where the device gets its certificates. Returns `None`
    /// if it does not use TLS, as the certificate authenticates a TLS connection.
    pub fn new(
        key: Arc<dyn DeviceKey>,
        dir: &Path,
        api_url: &Url,
        token: SecretString,
        user_agent: String,
        socket_factory: Arc<dyn SocketFactory<TcpSocket>>,
    ) -> Option<Self> {
        let Some(url) = enroll_url(api_url) else {
            tracing::debug!("The API URL does not use TLS");

            return None;
        };
        let path = dir.join(CERTIFICATE_FILE);

        let saved = match Certificate::load(&path) {
            Ok(Some(certificate)) if certificate.public_point == key.public_key().as_bytes() => {
                saved_certificate(certificate, key.clone())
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

        Some(Self {
            enroller: Enroller {
                key,
                path,
                url,
                token,
                user_agent,
                socket_factory,
            },
            saved,
            renewal: Renewal::Idle,
        })
    }

    fn request(&self) -> BoxFuture<'static, Result<EnrolledCertificate, IssueError>> {
        let enroller = self.enroller.clone();
        async move { enroller.run().await }.boxed()
    }
}

impl IdentitySource for FirezoneTlsEnrollment {
    fn poll(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), IssueError>> {
        let mut updated = Poll::Pending;
        loop {
            match &mut self.renewal {
                Renewal::Idle => {
                    self.renewal = match &self.saved {
                        Some(saved) => {
                            let delay = Duration::try_from(
                                saved.validity.renew_at.duration_since(Timestamp::now()),
                            )
                            .unwrap_or_default();
                            Renewal::Waiting(Box::pin(tokio::time::sleep(delay)))
                        }
                        None => Renewal::Requesting(self.request()),
                    };
                }
                Renewal::Waiting(sleep) => match sleep.as_mut().poll(cx) {
                    Poll::Pending => return updated,
                    Poll::Ready(()) => self.renewal = Renewal::Requesting(self.request()),
                },
                Renewal::Requesting(request) => match request.as_mut().poll(cx) {
                    Poll::Pending => return updated,
                    Poll::Ready(result) => {
                        self.renewal = Renewal::Idle;
                        self.saved = Some(result?);
                        updated = Poll::Ready(Ok(()));
                    }
                },
            }
        }
    }

    fn identity(&self) -> Option<(ClientTlsIdentity, Timestamp)> {
        self.saved
            .as_ref()
            .map(|saved| (saved.certificate.clone(), saved.validity.not_after))
    }

    fn reject(&mut self) {
        self.saved = None;
        if matches!(self.renewal, Renewal::Waiting(_)) {
            self.renewal = Renewal::Idle;
        }
    }
}

fn saved_certificate(
    certificate: Certificate,
    key: Arc<dyn DeviceKey>,
) -> Option<EnrolledCertificate> {
    if !certificate.is_current() {
        return None;
    }

    match enrolled_certificate(certificate, key) {
        Ok(enrolled) => Some(enrolled),
        Err(e) => {
            tracing::debug!("Failed to use the saved device certificate: {e:#}");

            None
        }
    }
}

fn enrolled_certificate(
    certificate: Certificate,
    key: Arc<dyn DeviceKey>,
) -> Result<EnrolledCertificate> {
    let validity = certificate.validity();
    let certificate = tls::client_identity(certificate.der, key)?;
    Ok(EnrolledCertificate {
        certificate,
        validity,
    })
}

impl Enroller {
    async fn run(self) -> Result<EnrolledCertificate, IssueError> {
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

    async fn once(&self) -> Result<EnrolledCertificate, Failure> {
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
        if certificate.public_point != self.key.public_key().as_bytes() {
            return Err(anyhow::anyhow!("The portal certified another key").into());
        }

        if !certificate.is_current() {
            return Err(anyhow::anyhow!(
                "The portal issued a certificate outside its validity period"
            )
            .into());
        }
        let enrolled = enrolled_certificate(certificate, self.key.clone())?;
        certificate::save(&self.path, &issued.certificate, &issued.ca_certificate)?;

        tracing::info!(
            expires_in = %enrolled.validity.not_after.duration_since(Timestamp::now()),
            "Got a device certificate"
        );

        Ok(enrolled)
    }
}

/// `POST /device/certificate` on the API host, if the API URL uses TLS.
fn enroll_url(api_url: &Url) -> Option<Url> {
    let mut url = api_url.clone();

    match url.scheme() {
        "https" => {}
        "wss" => {}
        _ => return None,
    }
    url.set_scheme("https").ok()?;
    url.set_query(None);
    url.set_path("/device/certificate");

    Some(url)
}

#[cfg(test)]
mod tests {
    use aws_lc_rs::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _};
    use base64::Engine as _;
    use device_key::{PublicKey, SignError};

    use super::*;

    #[test]
    fn enroll_url_is_on_the_api_host_over_https() {
        let url = enroll_url(&"wss://api.firezone.dev/".parse().unwrap()).unwrap();

        assert_eq!(url.as_str(), "https://api.firezone.dev/device/certificate");
    }

    #[test]
    fn enroll_url_needs_tls() {
        let result = enroll_url(&"ws://localhost:8081/".parse().unwrap());

        assert!(result.is_none());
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
            key.public_key().as_bytes()
        );
        aws_lc_rs::signature::UnparsedPublicKey::new(
            &aws_lc_rs::signature::ECDSA_P256_SHA256_ASN1,
            key.public_key().as_bytes(),
        )
        .verify(info.raw, csr.signature_value.data.as_ref())
        .unwrap();
    }

    #[test]
    fn renewal_is_between_55_and_70_percent_of_the_lifetime() {
        let not_before = Timestamp::from_second(1_000_000).unwrap();
        let lifetime = jiff::SignedDuration::from_hours(90 * 24);
        let certificate = Certificate {
            der: Vec::new().into(),
            public_point: Vec::new(),
            not_before,
            not_after: not_before + lifetime,
        };

        for _ in 0..100 {
            let elapsed = certificate.validity().renew_at.duration_since(not_before);

            assert!(elapsed >= lifetime.mul_f64(0.55));
            assert!(elapsed <= lifetime.mul_f64(0.70));
        }
    }

    #[test]
    fn presents_the_certificate_saved_for_the_key() {
        let key = Arc::new(TestKey::new());
        let dir = tempfile::tempdir().unwrap();
        save_certificate_for(&key, dir.path());

        let enrollment = new_enrollment(key, dir.path());

        assert!(enrollment.identity().is_some());
    }

    #[test]
    fn presents_nothing_for_a_certificate_of_another_key() {
        let dir = tempfile::tempdir().unwrap();
        save_certificate_for(&TestKey::new(), dir.path());

        let enrollment = new_enrollment(Arc::new(TestKey::new()), dir.path());

        assert!(enrollment.identity().is_none());
    }

    fn new_enrollment(key: Arc<TestKey>, dir: &Path) -> FirezoneTlsEnrollment {
        FirezoneTlsEnrollment::new(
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
            let rng = aws_lc_rs::rand::SystemRandom::new();
            let pkcs8 =
                EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
            let key_pair =
                EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8.as_ref()).unwrap();

            Self {
                key_pair,
                pkcs8: pkcs8.as_ref().to_vec(),
            }
        }
    }

    impl DeviceKey for TestKey {
        fn public_key(&self) -> PublicKey {
            PublicKey::try_from(self.key_pair.public_key().as_ref()).unwrap()
        }

        fn sign(&self, message: &[u8]) -> Result<Vec<u8>, SignError> {
            let signature = self
                .key_pair
                .sign(&aws_lc_rs::rand::SystemRandom::new(), message)
                .map_err(|_| SignError::Permanent("Failed to sign".to_owned()))?;

            Ok(signature.as_ref().to_vec())
        }
    }
}
