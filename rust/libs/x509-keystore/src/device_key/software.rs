//! A P-256 key in a PKCS#8 file that only the service user can read.

use std::{fmt, path::Path};

use anyhow::{Context as _, Result};
use ring::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair as _},
};
use rustls::{SignatureAlgorithm, SignatureScheme};
use x509_credential::{DeviceKey, KeyKind, PrivateKey, SigningError};

pub(crate) struct SoftwareKey {
    key_pair: EcdsaKeyPair,
    rng: SystemRandom,
}

impl SoftwareKey {
    pub(crate) fn load(path: &Path) -> Result<Self> {
        super::secure_file(path)?;

        let pkcs8 = std::fs::read(path)
            .with_context(|| format!("Failed to read the device key `{}`", path.display()))?;

        Self::from_pkcs8(&pkcs8)
    }

    pub(crate) fn create(path: &Path) -> Result<Self> {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng)
            .map_err(|_| anyhow::anyhow!("Failed to generate a P-256 key"))?;

        atomicfs::write(path, pkcs8.as_ref())
            .with_context(|| format!("Failed to save the device key `{}`", path.display()))?;
        super::secure_file(path)?;

        Self::from_pkcs8(pkcs8.as_ref())
    }

    fn from_pkcs8(pkcs8: &[u8]) -> Result<Self> {
        let rng = SystemRandom::new();
        let key_pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8, &rng)
            .map_err(|e| anyhow::anyhow!("The device key is not a P-256 key: {e}"))?;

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

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use ring::signature::{ECDSA_P256_SHA256_ASN1, UnparsedPublicKey};

    use super::*;

    #[test]
    fn a_created_key_loads_back_and_signs() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("device-key.p8");

        let created = SoftwareKey::create(&path).unwrap();
        let loaded = SoftwareKey::load(&path).unwrap();

        assert_eq!(created.public_point(), loaded.public_point());

        let signature = loaded
            .sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"hello")
            .unwrap();
        UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, created.public_point())
            .verify(b"hello", &signature)
            .unwrap();
    }

    #[test]
    fn loading_fixes_a_key_file_others_can_read() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("device-key.p8");
        SoftwareKey::create(&path).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();

        SoftwareKey::load(&path).unwrap();

        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
}
