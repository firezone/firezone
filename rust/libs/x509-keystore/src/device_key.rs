//! The P-256 key a device holds for its Firezone device certificate.
//!
//! Where the service can open the TPM, the key is created in it. Otherwise it is a software key
//! that only the service can read.

use std::{path::Path, sync::Arc};

use anyhow::Result;
use x509_credential::DeviceKey;

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
use linux as platform;

#[cfg(not(target_os = "linux"))]
mod unsupported;
#[cfg(not(target_os = "linux"))]
use unsupported as platform;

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
