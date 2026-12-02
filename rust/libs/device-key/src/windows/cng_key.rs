//! The device key as a CNG machine key that only SYSTEM can use.
//!
//! The key is created in the Microsoft Platform Crypto Provider, which keeps it in the TPM, and
//! in the Microsoft Software Key Storage Provider where there is no usable TPM. Neither lets the
//! key be exported.

use std::{
    fmt, slice,
    sync::{Mutex, PoisonError},
};

use crate::{DeviceKey, KeyKind, der};
use anyhow::{Context as _, Result, bail};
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
                NCryptSetProperty, NCryptSignHash,
            },
            DACL_SECURITY_INFORMATION, GetSecurityDescriptorLength,
        },
    },
    core::{PCWSTR, w},
};

const KEY_NAME: PCWSTR = w!("Firezone Device Key");

/// A protected DACL that allows SYSTEM alone, so not even Administrators can use the key.
const KEY_SDDL: &str = "D:P(A;;GA;;;SY)";

/// The providers to keep the key in, preferred first.
const PROVIDERS: [(PCWSTR, KeyKind); 2] = [
    (MS_PLATFORM_CRYPTO_PROVIDER, KeyKind::Hardware),
    (MS_KEY_STORAGE_PROVIDER, KeyKind::Software),
];

/// Opens the device key in the first provider that has it, or returns `None` if none has.
pub(crate) fn open() -> Result<Option<CngKey>> {
    for (provider, kind) in PROVIDERS {
        // SAFETY: `provider` names one of the system's key storage providers.
        let Some(key) = (unsafe { open_key(provider, kind) })? else {
            continue;
        };

        // SAFETY: `key` owns an open key handle.
        unsafe { restrict_to_system(key.key) }
            .context("Failed to restrict the device key to SYSTEM")?;

        return Ok(Some(key));
    }

    Ok(None)
}

/// Creates the device key in the first provider that can make it.
pub(crate) fn create() -> Result<CngKey> {
    for (provider, kind) in PROVIDERS {
        // SAFETY: `provider` names one of the system's key storage providers.
        match unsafe { create_key(provider, kind) } {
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
pub(crate) struct CngKey {
    provider: NCRYPT_PROV_HANDLE,
    key: NCRYPT_KEY_HANDLE,
    kind: KeyKind,
    point: Vec<u8>,
    /// One signature at a time, as providers need not sign concurrently with one handle.
    signing: Mutex<()>,
}

// SAFETY: CNG handles may be used from any thread; signatures are serialised by `signing`.
unsafe impl Send for CngKey {}
// SAFETY: see the `Send` implementation above.
unsafe impl Sync for CngKey {}

impl fmt::Debug for CngKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CngKey")
            .field("kind", &self.kind)
            .finish_non_exhaustive()
    }
}

impl Drop for CngKey {
    fn drop(&mut self) {
        // SAFETY: this value owns both handles, and [`CngKey::delete`] clears the key handle
        // it freed.
        unsafe {
            if self.key.0 != 0 {
                let _ = NCryptFreeObject(NCRYPT_HANDLE(self.key.0));
            }
            let _ = NCryptFreeObject(NCRYPT_HANDLE(self.provider.0));
        }
    }
}

impl DeviceKey for CngKey {
    fn kind(&self) -> KeyKind {
        self.kind
    }

    fn public_point(&self) -> &[u8] {
        &self.point
    }

    fn sign(&self, message: &[u8]) -> Result<Vec<u8>> {
        let _guard = self.signing.lock().unwrap_or_else(PoisonError::into_inner);
        // SAFETY: `self.key` is an open ECDSA key handle.
        let raw = unsafe { sign_hash(self.key, &Sha256::digest(message)) }?;
        let signature = der::ecdsa_signature(&raw)?;

        Ok(signature)
    }
}

/// Opens the device key in `provider`, or returns `None` if the provider has none.
unsafe fn open_key(provider_name: PCWSTR, kind: KeyKind) -> Result<Option<CngKey>> {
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

    let key = unsafe { CngKey::new(provider, key, kind) }?;

    Ok(Some(key))
}

/// Creates the device key in `provider`, restricted to SYSTEM.
unsafe fn create_key(provider_name: PCWSTR, kind: KeyKind) -> Result<CngKey> {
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

    let key = unsafe { CngKey::new(provider, key, kind) }?;

    // Proves that the provider signs with the key before we commit to it.
    key.sign(&[])?;

    Ok(key)
}

impl CngKey {
    /// Deletes the key from its provider.
    pub(crate) fn delete(mut self) -> Result<()> {
        // SAFETY: `self.key` is an open key handle that this value owns. Deleting the key frees
        // the handle, so it is cleared before `Drop` runs.
        let deleted = unsafe { NCryptDeleteKey(self.key, NCRYPT_SILENT_FLAG.0) };
        self.key = NCRYPT_KEY_HANDLE::default();
        deleted.context("Failed to delete the device key")?;

        Ok(())
    }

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

/// Signs `hash` with an ECDSA key and returns the raw `r || s`.
unsafe fn sign_hash(key: NCRYPT_KEY_HANDLE, hash: &[u8]) -> Result<Vec<u8>> {
    let mut needed = 0;
    unsafe { NCryptSignHash(key, None, hash, None, &mut needed, NCRYPT_SILENT_FLAG) }
        .context("Failed to size the signature")?;

    let mut signature = vec![0; needed as usize];
    let mut written = 0;
    unsafe {
        NCryptSignHash(
            key,
            None,
            hash,
            Some(&mut signature),
            &mut written,
            NCRYPT_SILENT_FLAG,
        )
    }
    .context("Failed to sign with the device key")?;
    signature.truncate(written as usize);

    Ok(signature)
}
