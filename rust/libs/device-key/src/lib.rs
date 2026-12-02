//! The P-256 key a device proves its identity with.
//!
//! The portal's device CA issues certificates only for P-256 keys, so every key is an ECDSA
//! P-256 key that signs with SHA-256. The key belongs to the machine: it is kept where only the
//! Firezone service can use it.
//!
//! Where the service can open the TPM, the key is created in it. Otherwise it is a software key
//! that only the service can use, bound to the machine it was created on.

use std::{fmt, path::Path, sync::Arc};

use anyhow::Result;

#[cfg(any(target_os = "linux", target_os = "windows", test))]
mod der;

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
mod tpm;
#[cfg(target_os = "linux")]
use linux as platform;

#[cfg(target_os = "windows")]
mod windows;
#[cfg(target_os = "windows")]
use windows as platform;

#[cfg(not(any(target_os = "linux", target_os = "windows")))]
mod unsupported;
#[cfg(not(any(target_os = "linux", target_os = "windows")))]
use unsupported as platform;

/// A device key.
pub trait DeviceKey: fmt::Debug + Send + Sync {
    fn kind(&self) -> KeyKind;

    /// Returns the public key as an uncompressed SEC1 point (`04 || x || y`).
    fn public_point(&self) -> &[u8];

    /// Signs the SHA-256 digest of `message` and returns the DER-encoded ECDSA signature.
    ///
    /// # Errors
    ///
    /// Returns an error if the key store cannot sign.
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyKind {
    /// A hardware key store, such as a TPM, that never releases the key.
    Hardware,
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

/// Loads the device key from `dir`, or creates it there.
///
/// `dir` must exist, and only the service should be able to write to it.
///
/// Returns `None` on platforms where this crate keeps no device key.
///
/// # Errors
///
/// Returns an error if the key cannot be loaded or saved. The device must not start without its
/// key.
pub fn load_or_create(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    let key = platform::load_or_create(dir)?;

    Ok(key)
}
