//! The device key as a CNG machine key that only SYSTEM can use.
//!
//! The key is created in the Microsoft Platform Crypto Provider, which keeps it in the TPM, and
//! in the Microsoft Software Key Storage Provider where there is no usable TPM. Neither lets the
//! key be exported.

use std::{
    fmt, slice,
    sync::{Mutex, PoisonError},
};

use anyhow::{Context as _, Result, bail};
use rustls::SignatureScheme;
use sha2::{Digest as _, Sha256};
use windows::{
    Win32::{
        Foundation::{NTE_BAD_KEYSET, NTE_NO_KEY, NTE_NOT_FOUND},
        Security::{
            Cryptography::{
                BCRYPT_ECCPUBLIC_BLOB, BCRYPT_ECDSA_P256_ALGORITHM, BCRYPT_ECDSA_PUBLIC_P256_MAGIC,
                CERT_KEY_SPEC, MS_KEY_STORAGE_PROVIDER, MS_PLATFORM_CRYPTO_PROVIDER, NCRYPT_FLAGS,
                NCRYPT_HANDLE, NCRYPT_KEY_HANDLE, NCRYPT_MACHINE_KEY_FLAG,
                NCRYPT_OVERWRITE_KEY_FLAG, NCRYPT_PROV_HANDLE, NCRYPT_SECURITY_DESCR_PROPERTY,
                NCRYPT_SILENT_FLAG, NCryptCreatePersistedKey, NCryptDeleteKey, NCryptExportKey,
                NCryptFinalizeKey, NCryptFreeObject, NCryptOpenKey, NCryptOpenStorageProvider,
                NCryptSetProperty,
            },
            DACL_SECURITY_INFORMATION, GetSecurityDescriptorLength,
        },
    },
    core::{PCWSTR, w},
};
use x509_credential::{DeviceKey, KeyKind, PrivateKey, SigningError};

use crate::sign;

const KEY_NAME: PCWSTR = w!("Firezone Device Key");

/// A protected DACL that allows SYSTEM alone, so not even Administrators can use the key.
const KEY_SDDL: &str = "D:P(A;;GA;;;SY)";

/// The providers to keep the key in, preferred first.
const PROVIDERS: [(PCWSTR, KeyKind); 2] = [
    (MS_PLATFORM_CRYPTO_PROVIDER, KeyKind::Hardware),
    (MS_KEY_STORAGE_PROVIDER, KeyKind::Software),
];

pub(crate) fn load_or_create() -> Result<CngDeviceKey> {
    for (provider, kind) in PROVIDERS {
        let Some(key) = (unsafe { open(provider, kind) })? else {
            continue;
        };

        unsafe { restrict_to_system(key.key) }
            .context("Failed to restrict the device key to SYSTEM")?;

        return Ok(key);
    }

    for (provider, kind) in PROVIDERS {
        match unsafe { create(provider, kind) } {
            Ok(key) => {
                tracing::info!(%kind, "Created the device key");

                return Ok(key);
            }
            Err(e) => tracing::debug!(%kind, "Cannot create the device key: {e:#}"),
        }
    }

    bail!("No key storage provider can create the device key")
}

/// A persisted CNG key, with the provider it was opened through.
pub(crate) struct CngDeviceKey {
    provider: NCRYPT_PROV_HANDLE,
    key: NCRYPT_KEY_HANDLE,
    kind: KeyKind,
    point: Vec<u8>,
    /// One signature at a time, as providers need not sign concurrently with one handle.
    signing: Mutex<()>,
}

// SAFETY: CNG handles may be used from any thread; signatures are serialised by `signing`.
unsafe impl Send for CngDeviceKey {}
// SAFETY: see the `Send` implementation above.
unsafe impl Sync for CngDeviceKey {}

impl fmt::Debug for CngDeviceKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CngDeviceKey")
            .field("kind", &self.kind)
            .finish_non_exhaustive()
    }
}

impl Drop for CngDeviceKey {
    fn drop(&mut self) {
        unsafe {
            let _ = NCryptFreeObject(NCRYPT_HANDLE(self.key.0));
            let _ = NCryptFreeObject(NCRYPT_HANDLE(self.provider.0));
        }
    }
}

impl PrivateKey for CngDeviceKey {
    fn supported_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }

    fn algorithm(&self) -> rustls::SignatureAlgorithm {
        rustls::SignatureAlgorithm::ECDSA
    }

    fn sign(&self, scheme: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError> {
        if scheme != SignatureScheme::ECDSA_NISTP256_SHA256 {
            return Err(SigningError::UnsupportedScheme(scheme));
        }

        let _guard = self.signing.lock().unwrap_or_else(PoisonError::into_inner);
        let raw = unsafe {
            super::sign_hash(self.key, None, &Sha256::digest(message), NCRYPT_SILENT_FLAG)
        }?;

        sign::der_encode_ecdsa_signature(&raw)
    }
}

impl DeviceKey for CngDeviceKey {
    fn kind(&self) -> KeyKind {
        self.kind
    }

    fn public_point(&self) -> &[u8] {
        &self.point
    }
}

/// Opens the device key in `provider`, or returns `None` if the provider has none.
unsafe fn open(provider_name: PCWSTR, kind: KeyKind) -> Result<Option<CngDeviceKey>> {
    let Some(provider) = (unsafe { open_provider(provider_name) }) else {
        return Ok(None);
    };

    let mut key = NCRYPT_KEY_HANDLE::default();
    let opened = unsafe {
        NCryptOpenKey(
            provider,
            &mut key,
            KEY_NAME,
            CERT_KEY_SPEC(0),
            NCRYPT_MACHINE_KEY_FLAG | NCRYPT_SILENT_FLAG,
        )
    };

    if let Err(e) = opened {
        unsafe {
            let _ = NCryptFreeObject(NCRYPT_HANDLE(provider.0));
        }

        let code = e.code();
        if code == NTE_BAD_KEYSET || code == NTE_NO_KEY || code == NTE_NOT_FOUND {
            return Ok(None);
        }

        return Err(e).context("Failed to open the device key");
    }

    let key = unsafe { CngDeviceKey::new(provider, key, kind) }?;

    Ok(Some(key))
}

/// Creates the device key in `provider`, restricted to SYSTEM.
unsafe fn create(provider_name: PCWSTR, kind: KeyKind) -> Result<CngDeviceKey> {
    let provider = unsafe { open_provider(provider_name) }
        .context("The key storage provider is not available")?;

    let mut key = NCRYPT_KEY_HANDLE::default();
    let created = unsafe {
        NCryptCreatePersistedKey(
            provider,
            &mut key,
            BCRYPT_ECDSA_P256_ALGORITHM,
            KEY_NAME,
            CERT_KEY_SPEC(0),
            NCRYPT_MACHINE_KEY_FLAG | NCRYPT_OVERWRITE_KEY_FLAG,
        )
    };
    if let Err(e) = created {
        unsafe {
            let _ = NCryptFreeObject(NCRYPT_HANDLE(provider.0));
        }

        return Err(e).context("Failed to create the device key");
    }

    let finalized = unsafe { NCryptFinalizeKey(key, NCRYPT_SILENT_FLAG) }
        .context("Failed to finalize the device key")
        .and_then(|()| {
            unsafe { restrict_to_system(key) }
                .context("Failed to restrict the device key to SYSTEM")
        });
    if let Err(e) = finalized {
        unsafe {
            // Deleting frees the key handle.
            let _ = NCryptDeleteKey(key, 0);
            let _ = NCryptFreeObject(NCRYPT_HANDLE(provider.0));
        }

        return Err(e);
    }

    let key = unsafe { CngDeviceKey::new(provider, key, kind) }?;

    // Proves that the provider signs with the key before we commit to it.
    key.sign(SignatureScheme::ECDSA_NISTP256_SHA256, &[])?;

    Ok(key)
}

impl CngDeviceKey {
    /// Takes ownership of both handles; they are freed on error too.
    unsafe fn new(
        provider: NCRYPT_PROV_HANDLE,
        key: NCRYPT_KEY_HANDLE,
        kind: KeyKind,
    ) -> Result<Self> {
        let mut device_key = Self {
            provider,
            key,
            kind,
            point: Vec::new(),
            signing: Mutex::new(()),
        };
        device_key.point = unsafe { public_point(key) }?;

        Ok(device_key)
    }
}

unsafe fn open_provider(name: PCWSTR) -> Option<NCRYPT_PROV_HANDLE> {
    let mut provider = NCRYPT_PROV_HANDLE::default();

    match unsafe { NCryptOpenStorageProvider(&mut provider, name, 0) } {
        Ok(()) => Some(provider),
        Err(e) => {
            tracing::debug!("Failed to open a key storage provider: {e}");

            None
        }
    }
}

unsafe fn restrict_to_system(key: NCRYPT_KEY_HANDLE) -> Result<()> {
    let descriptor = windows_security::SecurityDescriptor::from_sddl(KEY_SDDL)?;
    let raw = descriptor.as_raw();
    let length = unsafe { GetSecurityDescriptorLength(raw) } as usize;
    // SAFETY: `raw` is a self-relative descriptor of `length` bytes that `descriptor` owns.
    let bytes = unsafe { slice::from_raw_parts(raw.0.cast::<u8>(), length) };

    unsafe {
        NCryptSetProperty(
            NCRYPT_HANDLE(key.0),
            NCRYPT_SECURITY_DESCR_PROPERTY,
            bytes,
            NCRYPT_FLAGS(DACL_SECURITY_INFORMATION.0 | NCRYPT_SILENT_FLAG.0),
        )
    }?;

    Ok(())
}

/// Exports the public key as `04 || x || y`.
unsafe fn public_point(key: NCRYPT_KEY_HANDLE) -> Result<Vec<u8>> {
    let mut needed = 0;
    unsafe {
        NCryptExportKey(
            key,
            None,
            BCRYPT_ECCPUBLIC_BLOB,
            None,
            None,
            &mut needed,
            NCRYPT_SILENT_FLAG,
        )
    }
    .context("Failed to size the public key")?;

    let mut blob = vec![0; needed as usize];
    let mut written = 0;
    unsafe {
        NCryptExportKey(
            key,
            None,
            BCRYPT_ECCPUBLIC_BLOB,
            None,
            Some(&mut blob),
            &mut written,
            NCRYPT_SILENT_FLAG,
        )
    }
    .context("Failed to export the public key")?;
    blob.truncate(written as usize);

    // `BCRYPT_ECCKEY_BLOB` is the magic and the coordinate size, then x and y.
    anyhow::ensure!(
        blob.len() == 8 + 64,
        "The public key blob has the wrong size"
    );
    let magic = u32::from_le_bytes([blob[0], blob[1], blob[2], blob[3]]);
    anyhow::ensure!(
        magic == BCRYPT_ECDSA_PUBLIC_P256_MAGIC,
        "The device key is not a P-256 key"
    );

    let mut point = vec![0x04];
    point.extend(&blob[8..]);

    Ok(point)
}
