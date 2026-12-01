//! Client-side TLS building blocks for authenticating to the portal with an X.509 client certificate.
//!
//! The private key of such a certificate is managed by a platform keystore and is not exportable, so signing is delegated to the keystore through [`PrivateKey`].
//! Adapting that interface to rustls happens here, which keeps the keystore backends and the portal connection unaware of each other.
//! Backends implement [`PrivateKey`]: the Apple clients through UniFFI, Windows through CNG and Linux through PKCS#11.

use std::{
    fmt,
    sync::{Arc, PoisonError, RwLock},
};

use rustls::{
    SignatureAlgorithm, SignatureScheme,
    client::ResolvesClientCert,
    pki_types::CertificateDer,
    sign::{CertifiedKey, Signer, SigningKey},
};

/// An X.509 client certificate presented to the portal during the TLS handshake.
///
/// Constructing a `portal_socket::LoginUrl` with a certificate dials the portal's mTLS endpoint instead of the regular one.
/// This carries the client identity alone: how the portal's own certificate is verified belongs to `portal-socket`, so presenting a certificate cannot change it.
///
/// Clones share one slot: a certificate stored with [`ClientCertificate::replace`] is presented by every clone from the next handshake on.
#[derive(Debug, Clone)]
pub struct ClientCertificate(Arc<RwLock<Option<Arc<CertifiedKey>>>>);

impl ClientCertificate {
    /// Builds a client identity from a DER-encoded certificate chain and a platform-held key.
    ///
    /// # Errors
    ///
    /// Returns [`EmptyCertificateChain`] if the chain has no elements; rustls expects the end-entity certificate as its first one.
    pub fn new(
        chain: Vec<CertificateDer<'static>>,
        key: Arc<dyn PrivateKey>,
    ) -> Result<Self, EmptyCertificateChain> {
        let certificate = Self::pending();
        certificate.replace(chain, key)?;

        Ok(certificate)
    }

    /// Creates a slot that holds no certificate yet.
    ///
    /// Until [`ClientCertificate::replace`] fills it, a handshake presents no certificate.
    pub fn pending() -> Self {
        Self(Arc::new(RwLock::new(None)))
    }

    /// Presents `chain` and `key` from the next handshake on.
    ///
    /// # Errors
    ///
    /// Returns [`EmptyCertificateChain`] if the chain has no elements, and keeps the current certificate.
    pub fn replace(
        &self,
        chain: Vec<CertificateDer<'static>>,
        key: Arc<dyn PrivateKey>,
    ) -> Result<(), EmptyCertificateChain> {
        if chain.is_empty() {
            return Err(EmptyCertificateChain);
        }

        let certified_key = CertifiedKey::new(chain, Arc::new(PlatformSigningKey(key)));
        *self.0.write().unwrap_or_else(PoisonError::into_inner) = Some(Arc::new(certified_key));

        Ok(())
    }

    /// Offers this certificate whenever the portal asks for a client identity.
    pub fn resolver(&self) -> Arc<dyn ResolvesClientCert> {
        Arc::new(SlotResolver(self.0.clone()))
    }

    #[cfg(test)]
    fn current(&self) -> Option<Arc<CertifiedKey>> {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

/// Resolves to whatever certificate the slot holds when the portal asks.
#[derive(Debug)]
struct SlotResolver(Arc<RwLock<Option<Arc<CertifiedKey>>>>);

impl ResolvesClientCert for SlotResolver {
    fn resolve(
        &self,
        _root_hint_subjects: &[&[u8]],
        _sigschemes: &[SignatureScheme],
    ) -> Option<Arc<CertifiedKey>> {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn has_certs(&self) -> bool {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some()
    }
}

/// The private key a device holds for its Firezone device certificate.
///
/// The portal's device CA issues certificates only for P-256 keys, so every implementation is an ECDSA P-256 key that signs with SHA-256.
/// The key belongs to the machine: implementations keep it where only the Firezone service can use it.
pub trait DeviceKey: PrivateKey {
    /// Returns where the key is kept.
    fn kind(&self) -> KeyKind;

    /// Returns the public key as an uncompressed SEC1 point (`04 || x || y`).
    fn public_point(&self) -> &[u8];
}

/// Where a [`DeviceKey`] is kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyKind {
    /// A hardware key store, such as a TPM, that never releases the key.
    Hardware,
    /// A key that the operating system protects in software.
    Software,
}

impl fmt::Display for KeyKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            KeyKind::Hardware => f.write_str("hardware"),
            KeyKind::Software => f.write_str("software"),
        }
    }
}

/// A private key that is held by a platform keystore.
///
/// Implementations sign by asking the keystore to do so; the key material itself never becomes available to us.
pub trait PrivateKey: fmt::Debug + Send + Sync {
    /// Returns the TLS signature schemes this key can sign with, most preferred first.
    fn supported_schemes(&self) -> Vec<SignatureScheme>;

    /// Returns the algorithm of this key.
    fn algorithm(&self) -> SignatureAlgorithm;

    /// Signs the unhashed TLS handshake message with the requested scheme.
    ///
    /// # Errors
    ///
    /// Returns a [`SigningError`] if the keystore refuses or fails to sign, or if `scheme` is not one of [`PrivateKey::supported_schemes`].
    fn sign(&self, scheme: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError>;
}

/// A platform keystore failed to sign a TLS handshake message.
///
/// [`rustls::Error::Other`] carries this error through the TLS stack with its type intact, allowing `portal-socket` to downcast it back out.
/// The concrete type is what makes a failed client signature distinguishable from a failed server certificate verification, which rustls reports as [`rustls::Error::General`] or as [`rustls::Error::Other`] depending on the verifier.
///
/// Variants name the cause as the platform reports it, so that the decision of which causes are terminal is made once here rather than separately by each keystore implementation.
#[derive(Debug, thiserror::Error)]
pub enum SigningError {
    /// The keystore no longer holds the private key of the certificate we selected.
    #[error("the keystore no longer holds the private key: {0}")]
    KeyUnavailable(String),
    /// The keystore refused to use the private key, e.g. because a confirmation prompt was declined or we lack permission on the key.
    #[error("the keystore refused to use the private key: {0}")]
    AccessDenied(String),
    /// The keystore cannot produce a signature for the scheme rustls picked.
    #[error("the keystore cannot sign with {0:?}")]
    UnsupportedScheme(SignatureScheme),
    /// The keystore failed to sign for a reason that is neither the key's absence nor a refusal.
    #[error("the keystore failed to sign: {0}")]
    Keystore(String),
}

/// A certificate chain offered as a client identity had no elements.
#[derive(Debug, thiserror::Error)]
#[error("the client certificate chain is empty")]
pub struct EmptyCertificateChain;

#[derive(Debug)]
struct PlatformSigningKey(Arc<dyn PrivateKey>);

impl SigningKey for PlatformSigningKey {
    fn choose_scheme(&self, offered: &[SignatureScheme]) -> Option<Box<dyn Signer>> {
        let scheme = self
            .0
            .supported_schemes()
            .into_iter()
            .find(|scheme| offered.contains(scheme))?;

        Some(Box::new(PlatformSigner {
            key: self.0.clone(),
            scheme,
        }))
    }

    fn algorithm(&self) -> SignatureAlgorithm {
        self.0.algorithm()
    }
}

#[derive(Debug)]
struct PlatformSigner {
    key: Arc<dyn PrivateKey>,
    scheme: SignatureScheme,
}

impl Signer for PlatformSigner {
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, rustls::Error> {
        let signature = self
            .key
            .sign(self.scheme, message)
            .map_err(|e| rustls::Error::Other(rustls::OtherError(Arc::new(e))))?;

        Ok(signature)
    }

    fn scheme(&self) -> SignatureScheme {
        self.scheme
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chooses_a_mutually_supported_scheme_and_delegates_signing() {
        let certificate = ClientCertificate::new(
            vec![CertificateDer::from(vec![1, 2, 3])],
            Arc::new(MockKey {
                schemes: vec![
                    SignatureScheme::RSA_PSS_SHA512,
                    SignatureScheme::RSA_PSS_SHA256,
                ],
            }),
        )
        .expect("mock key should produce a client certificate");

        let signer = certificate
            .current()
            .expect("a certificate should be stored")
            .key
            .choose_scheme(&[
                SignatureScheme::ECDSA_NISTP256_SHA256,
                SignatureScheme::RSA_PSS_SHA256,
            ])
            .expect("RSA-PSS SHA-256 should be mutually supported");

        assert_eq!(signer.scheme(), SignatureScheme::RSA_PSS_SHA256);
        assert_eq!(
            signer.sign(&[4, 5]).expect("mock signing should succeed"),
            vec![4, 5, 0x08, 0x04]
        );
    }

    #[test]
    fn rejects_an_empty_certificate_chain() {
        let error = ClientCertificate::new(
            Vec::new(),
            Arc::new(MockKey {
                schemes: vec![SignatureScheme::ECDSA_NISTP256_SHA256],
            }),
        )
        .expect_err("an empty chain should be rejected");

        assert_eq!(error.to_string(), "the client certificate chain is empty");
    }

    #[test]
    fn offers_the_certificate_to_a_server_that_asks_for_one() {
        let certificate = ClientCertificate::new(
            vec![CertificateDer::from(vec![1, 2, 3])],
            Arc::new(MockKey {
                schemes: vec![SignatureScheme::RSA_PSS_SHA256],
            }),
        )
        .expect("mock key should produce a client certificate");

        let resolver = certificate.resolver();

        assert!(resolver.has_certs());
        assert_eq!(
            resolver
                .resolve(&[], &[SignatureScheme::RSA_PSS_SHA256])
                .expect("the certificate should be offered")
                .cert,
            vec![CertificateDer::from(vec![1, 2, 3])]
        );
    }

    #[test]
    fn a_pending_certificate_offers_nothing_until_replaced() {
        let certificate = ClientCertificate::pending();
        let resolver = certificate.resolver();

        assert!(!resolver.has_certs());

        certificate
            .clone()
            .replace(
                vec![CertificateDer::from(vec![7])],
                Arc::new(MockKey {
                    schemes: vec![SignatureScheme::RSA_PSS_SHA256],
                }),
            )
            .expect("a chain with a certificate should be stored");

        assert!(resolver.has_certs());
        assert_eq!(
            resolver
                .resolve(&[], &[SignatureScheme::RSA_PSS_SHA256])
                .expect("the stored certificate should be offered")
                .cert,
            vec![CertificateDer::from(vec![7])]
        );
    }

    #[test]
    fn reports_signing_failures_as_a_downcastable_other_error() {
        let certificate = ClientCertificate::new(
            vec![CertificateDer::from(vec![1, 2, 3])],
            Arc::new(FailingKey),
        )
        .expect("failing key should produce a client certificate");
        let signer = certificate
            .current()
            .expect("a certificate should be stored")
            .key
            .choose_scheme(&[SignatureScheme::ECDSA_NISTP256_SHA256])
            .expect("ECDSA NIST P-256 should be mutually supported");

        let error = signer
            .sign(&[4, 5])
            .expect_err("the failing key should not sign");

        let rustls::Error::Other(other) = error else {
            panic!("expected `rustls::Error::Other`, got {error:?}");
        };
        let signing_error = other
            .0
            .downcast_ref::<SigningError>()
            .expect("expected a `SigningError`");
        assert!(
            matches!(signing_error, SigningError::AccessDenied(_)),
            "got {signing_error:?}"
        );
    }

    #[derive(Debug)]
    struct MockKey {
        schemes: Vec<SignatureScheme>,
    }

    impl PrivateKey for MockKey {
        fn supported_schemes(&self) -> Vec<SignatureScheme> {
            self.schemes.clone()
        }

        fn algorithm(&self) -> SignatureAlgorithm {
            SignatureAlgorithm::RSA
        }

        fn sign(&self, scheme: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError> {
            assert_eq!(scheme, SignatureScheme::RSA_PSS_SHA256);

            Ok([message, &[0x08, 0x04]].concat())
        }
    }

    #[derive(Debug)]
    struct FailingKey;

    impl PrivateKey for FailingKey {
        fn supported_schemes(&self) -> Vec<SignatureScheme> {
            vec![SignatureScheme::ECDSA_NISTP256_SHA256]
        }

        fn algorithm(&self) -> SignatureAlgorithm {
            SignatureAlgorithm::ECDSA
        }

        fn sign(&self, _: SignatureScheme, _: &[u8]) -> Result<Vec<u8>, SigningError> {
            Err(SigningError::AccessDenied(
                "the user declined the keystore prompt".to_owned(),
            ))
        }
    }
}
