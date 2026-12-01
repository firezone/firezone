//! A P-256 key in a PKCS#8 file that only the service user can read.

use std::{fmt, path::Path};

use anyhow::{Context as _, Result};
use ring::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _},
};
use rustls::{SignatureAlgorithm, SignatureScheme};
use x509_credential::{DeviceKey, KeyKind, PrivateKey, SigningError};

pub(super) struct SoftwareKey {
    key_pair: EcdsaKeyPair,
    rng: SystemRandom,
}

impl SoftwareKey {
    pub(super) fn load(file: &Path) -> Result<Self> {
        super::restrict_to_owner(file)?;

        let pkcs8 = std::fs::read(file)
            .with_context(|| format!("Failed to read the device key `{}`", file.display()))?;
        let key = Self::from_pkcs8(&pkcs8)
            .with_context(|| format!("Failed to read the device key `{}`", file.display()))?;

        Ok(key)
    }

    pub(super) fn create(file: &Path) -> Result<Self> {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng)
            .map_err(|_| anyhow::anyhow!("Failed to generate a P-256 key"))?;

        atomicfs::write(file, pkcs8.as_ref())
            .with_context(|| format!("Failed to save the device key `{}`", file.display()))?;
        super::restrict_to_owner(file)?;

        let key = Self::from_pkcs8(pkcs8.as_ref())?;

        Ok(key)
    }

    fn from_pkcs8(pkcs8: &[u8]) -> Result<Self> {
        let rng = SystemRandom::new();
        let key_pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8, &rng)
            .map_err(|e| anyhow::anyhow!("Not a P-256 key: {e}"))?;

        Ok(Self { key_pair, rng })
    }
}

impl fmt::Debug for SoftwareKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SoftwareKey").finish_non_exhaustive()
    }
}

impl PrivateKey for SoftwareKey {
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

        let signature = self
            .key_pair
            .sign(&self.rng, message)
            .map_err(|_| SigningError::Keystore("Failed to sign with the device key".to_owned()))?;

        Ok(signature.as_ref().to_vec())
    }
}

impl DeviceKey for SoftwareKey {
    fn kind(&self) -> KeyKind {
        KeyKind::Software
    }

    fn public_point(&self) -> &[u8] {
        self.key_pair.public_key().as_ref()
    }
}
