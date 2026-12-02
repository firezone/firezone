//! Presents the device certificate and signs with the device key in the TLS handshake.

use std::sync::{Arc, PoisonError, RwLock};

use device_key::DeviceKey;
use rustls::{
    SignatureAlgorithm, SignatureScheme,
    client::ResolvesClientCert,
    pki_types::CertificateDer,
    sign::{CertifiedKey, Signer, SigningKey},
};

/// The certificate that the next handshake presents, which a new certificate replaces.
#[derive(Debug, Default)]
pub(crate) struct CertificateSlot(RwLock<Option<Arc<CertifiedKey>>>);

impl CertificateSlot {
    pub(crate) fn present(&self, certificate: CertificateDer<'static>, key: Arc<dyn DeviceKey>) {
        let certified_key = CertifiedKey::new(vec![certificate], Arc::new(DeviceSigningKey(key)));

        *self.0.write().unwrap_or_else(PoisonError::into_inner) = Some(Arc::new(certified_key));
    }

    fn current(&self) -> Option<Arc<CertifiedKey>> {
        self.0
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
}

impl ResolvesClientCert for CertificateSlot {
    fn resolve(
        &self,
        _root_hint_subjects: &[&[u8]],
        _sigschemes: &[SignatureScheme],
    ) -> Option<Arc<CertifiedKey>> {
        self.current()
    }

    fn has_certs(&self) -> bool {
        self.current().is_some()
    }
}

#[derive(Debug)]
struct DeviceSigningKey(Arc<dyn DeviceKey>);

impl SigningKey for DeviceSigningKey {
    fn choose_scheme(&self, offered: &[SignatureScheme]) -> Option<Box<dyn Signer>> {
        if !offered.contains(&SignatureScheme::ECDSA_NISTP256_SHA256) {
            return None;
        }

        Some(Box::new(DeviceSigner(self.0.clone())))
    }

    fn algorithm(&self) -> SignatureAlgorithm {
        SignatureAlgorithm::ECDSA
    }
}

#[derive(Debug)]
struct DeviceSigner(Arc<dyn DeviceKey>);

impl Signer for DeviceSigner {
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, rustls::Error> {
        let signature = self.0.sign(message).map_err(|e| {
            rustls::Error::General(format!("Failed to sign with the device key: {e:#}"))
        })?;

        Ok(signature)
    }

    fn scheme(&self) -> SignatureScheme {
        SignatureScheme::ECDSA_NISTP256_SHA256
    }
}
