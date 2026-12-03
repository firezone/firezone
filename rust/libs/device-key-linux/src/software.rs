//! A P-256 key in a PKCS#8 file that only the service user can read.

use std::{fmt, path::Path};

use anyhow::{Context as _, Result};
use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _},
};

use device_key::{DeviceKey, PublicKey, SignError};

pub(super) struct SoftwareKey {
    key_pair: EcdsaKeyPair,
    public_key: PublicKey,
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
        let key_pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8)
            .map_err(|e| anyhow::anyhow!("Not a P-256 key: {e}"))?;
        let public_key = PublicKey::try_from(key_pair.public_key().as_ref())?;

        Ok(Self {
            key_pair,
            public_key,
            rng,
        })
    }
}

impl fmt::Debug for SoftwareKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SoftwareKey").finish_non_exhaustive()
    }
}

impl DeviceKey for SoftwareKey {
    fn public_key(&self) -> PublicKey {
        self.public_key
    }

    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, SignError> {
        let signature = self
            .key_pair
            .sign(&self.rng, message)
            .map_err(|_| SignError::Permanent("Failed to sign".to_owned()))?;

        Ok(signature.as_ref().to_vec())
    }
}
