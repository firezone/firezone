use std::sync::Arc;

use anyhow::Result;
use client_tls_identity::{ClientTlsIdentity, PrivateKey, SigningError};
use device_key::{DeviceKey, SignError};
use rustls::{SignatureAlgorithm, SignatureScheme, pki_types::CertificateDer};

pub(crate) fn client_identity(
    certificate: CertificateDer<'static>,
    key: Arc<dyn DeviceKey>,
) -> Result<ClientTlsIdentity> {
    let certificate = ClientTlsIdentity::new(vec![certificate], Arc::new(DeviceSigningKey(key)))?;

    Ok(certificate)
}

#[derive(Debug)]
struct DeviceSigningKey(Arc<dyn DeviceKey>);

impl PrivateKey for DeviceSigningKey {
    fn supported_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }

    fn algorithm(&self) -> SignatureAlgorithm {
        SignatureAlgorithm::ECDSA
    }

    fn sign(&self, scheme: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError> {
        if scheme != SignatureScheme::ECDSA_NISTP256_SHA256 {
            return Err(SigningError::UnsupportedScheme(scheme));
        }

        let signature = match self.0.sign(message) {
            Ok(signature) => signature,
            Err(SignError::Transient(e)) => return Err(SigningError::Transient(e)),
            Err(SignError::Permanent(e)) => return Err(SigningError::KeyUnavailable(e)),
        };

        Ok(signature)
    }
}
