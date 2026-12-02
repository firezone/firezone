//! The device certificate on disk, and the CSR that asks for it.

use std::{
    path::Path,
    time::{Duration, SystemTime},
};

use anyhow::{Context as _, Result};
use device_key::DeviceKey;
use rcgen::{CertificateParams, DistinguishedName, PublicKeyData, SignatureAlgorithm, SigningKey};
use rustls::pki_types::CertificateDer;

use portal_socket::CertificateValidity;

/// A device certificate the portal issued.
#[derive(Debug, Clone)]
pub(crate) struct Certificate {
    pub(crate) der: CertificateDer<'static>,
    /// The certified public key, as `04 || x || y`.
    pub(crate) public_point: Vec<u8>,
    pub(crate) not_before: SystemTime,
    pub(crate) not_after: SystemTime,
}

impl Certificate {
    /// Parses the first certificate of a PEM document.
    pub(crate) fn from_pem(pem: &str) -> Result<Self> {
        let (_, pem) = x509_parser::pem::parse_x509_pem(pem.as_bytes())
            .map_err(|e| anyhow::anyhow!("Failed to read the PEM certificate: {e}"))?;

        Self::from_der(pem.contents)
    }

    fn from_der(der: Vec<u8>) -> Result<Self> {
        let (_, certificate) = x509_parser::parse_x509_certificate(&der)
            .map_err(|e| anyhow::anyhow!("Failed to parse the certificate: {e}"))?;

        let validity = certificate.validity();
        let public_point = certificate.public_key().subject_public_key.data.to_vec();

        Ok(Self {
            public_point,
            not_before: system_time(validity.not_before.timestamp())?,
            not_after: system_time(validity.not_after.timestamp())?,
            der: CertificateDer::from(der),
        })
    }

    /// Reads the certificate saved at `path`, or `None` if there is none.
    pub(crate) fn load(path: &Path) -> Result<Option<Self>> {
        let pem = match std::fs::read_to_string(path) {
            Ok(pem) => pem,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => {
                return Err(e).with_context(|| format!("Failed to read `{}`", path.display()));
            }
        };

        let certificate = Self::from_pem(&pem)?;

        Ok(Some(certificate))
    }

    /// Returns when the certificate expires, and a renewal point at random between 55% and 70%
    /// of its lifetime, so that devices that enrolled together renew apart.
    pub(crate) fn validity(&self) -> CertificateValidity {
        let lifetime = self
            .not_after
            .duration_since(self.not_before)
            .unwrap_or_default();

        CertificateValidity {
            not_after: self.not_after,
            renew_at: self.not_before + lifetime.mul_f64(0.55 + 0.15 * rand::random::<f64>()),
        }
    }
}

/// Saves the certificate and the CA certificate, as the portal sent them, next to the key.
pub(crate) fn save(path: &Path, certificate: &str, ca_certificate: &str) -> Result<()> {
    atomicfs::write(path, format!("{certificate}\n{ca_certificate}"))
        .with_context(|| format!("Failed to save `{}`", path.display()))?;

    Ok(())
}

/// Builds a PKCS#10 CSR for `key`, signed by it.
///
/// The portal reads only the key from it, so the subject is empty.
pub(crate) fn csr(key: &dyn DeviceKey) -> Result<Vec<u8>> {
    let mut params = CertificateParams::default();
    params.distinguished_name = DistinguishedName::new();

    let request = params
        .serialize_request(&CsrKey(key))
        .context("Failed to build the CSR")?;

    Ok(request.der().to_vec())
}

struct CsrKey<'a>(&'a dyn DeviceKey);

impl PublicKeyData for CsrKey<'_> {
    fn der_bytes(&self) -> &[u8] {
        self.0.public_point()
    }

    fn algorithm(&self) -> &'static SignatureAlgorithm {
        &rcgen::PKCS_ECDSA_P256_SHA256
    }
}

impl SigningKey for CsrKey<'_> {
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
        self.0.sign(message).map_err(|e| {
            tracing::debug!("Failed to sign the CSR: {e:#}");

            rcgen::Error::RemoteKeyError
        })
    }
}

fn system_time(unix_seconds: i64) -> Result<SystemTime> {
    let seconds = u64::try_from(unix_seconds).context("The certificate predates 1970")?;

    Ok(SystemTime::UNIX_EPOCH + Duration::from_secs(seconds))
}
