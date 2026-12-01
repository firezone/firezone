//! The P-256 key a device holds for its Firezone device certificate.
//!
//! The key is created once and belongs to the machine. Where the platform has a TPM that the
//! service can use, the key is created in it. Otherwise it is a software key that only the
//! service can read.
//!
//! | Platform | Hardware key                                    | Software key                                  |
//! | -------- | ----------------------------------------------- | --------------------------------------------- |
//! | Linux    | TPM through `/dev/tpmrm0`, wrapped key in a file | PKCS#8 file, mode `0600`, owned by the service user |
//! | Windows  | CNG machine key in the Platform Crypto Provider | CNG machine key in the Software Key Storage Provider |
//!
//! Both kinds of key are restricted to the service: SYSTEM on Windows, the service user on Linux.

use std::{path::Path, sync::Arc};

use anyhow::Result;
use x509_credential::DeviceKey;

#[cfg(any(target_os = "linux", all(test, unix)))]
mod software;

/// Loads the device key from `dir`, or creates it there.
///
/// `dir` must exist and be writable by the service. On Windows the key lives in CNG and `dir`
/// is not used.
///
/// Returns `None` on platforms where this crate does not keep device keys; their apps keep the
/// key themselves.
///
/// # Errors
///
/// Returns an error if the key cannot be loaded or saved, or if its file is readable by others
/// and its permissions cannot be fixed. The device must not start without its key.
pub fn load_or_create(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    platform::load_or_create(dir)
}

#[cfg(target_os = "linux")]
mod platform {
    use std::{path::Path, sync::Arc};

    use anyhow::{Context as _, Result};
    use x509_credential::DeviceKey;

    use super::software::SoftwareKey;
    use crate::linux::tpm::{self, TpmKey};

    /// The TPM-wrapped key. The TPM decrypts it only for itself, so the file holds no secret.
    const TPM_KEY_FILE: &str = "device-key.tpm";
    const SOFTWARE_KEY_FILE: &str = "device-key.p8";

    pub(super) fn load_or_create(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
        let tpm_path = dir.join(TPM_KEY_FILE);
        let software_path = dir.join(SOFTWARE_KEY_FILE);

        if tpm_path.exists() {
            super::secure_file(&tpm_path)?;

            match TpmKey::load(&tpm_path) {
                Ok(key) => return Ok(Some(Arc::new(key))),
                Err(tpm::Error::Device(e)) => {
                    return Err(e).context(
                        "The device key is in the TPM, but the TPM at `/dev/tpmrm0` cannot be opened",
                    );
                }
                Err(e) if e.is_refusal() => {
                    // The TPM was cleared or this is a copy of another machine's state: the key is gone.
                    tracing::warn!("The TPM no longer accepts the device key: {e}");

                    std::fs::remove_file(&tpm_path)
                        .context("Failed to remove the unusable device key")?;
                }
                Err(e) => return Err(e).context("Failed to load the device key into the TPM"),
            }
        }

        if software_path.exists() {
            return Ok(Some(Arc::new(SoftwareKey::load(&software_path)?)));
        }

        let tpm_error = match TpmKey::create(&tpm_path) {
            Ok(key) => {
                tracing::info!("Created the device key in the TPM");

                return Ok(Some(Arc::new(key)));
            }
            Err(e) => {
                let _ = std::fs::remove_file(&tpm_path);

                e
            }
        };

        let key = SoftwareKey::create(&software_path)?;
        // The software key stays for good, so say why the TPM was not used.
        tracing::info!("Created a software device key, the TPM cannot be used: {tpm_error}");

        Ok(Some(Arc::new(key)))
    }
}

#[cfg(target_os = "windows")]
mod platform {
    use std::{path::Path, sync::Arc};

    use anyhow::Result;
    use x509_credential::DeviceKey;

    pub(super) fn load_or_create(_: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
        let key = crate::windows::device_key::load_or_create()?;

        Ok(Some(Arc::new(key)))
    }
}

#[cfg(not(any(target_os = "linux", target_os = "windows")))]
mod platform {
    use std::{path::Path, sync::Arc};

    use anyhow::Result;
    use x509_credential::DeviceKey;

    #[expect(clippy::unnecessary_wraps, reason = "Matches the other platforms")]
    pub(super) fn load_or_create(_: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
        Ok(None)
    }
}

/// Makes sure that only the current user can read the file at `path`.
///
/// A file owned by someone else is taken over, and any access for the group or others is
/// removed.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn secure_file(path: &Path) -> Result<()> {
    use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};

    use anyhow::Context as _;

    let metadata = std::fs::symlink_metadata(path)
        .with_context(|| format!("Failed to read the metadata of `{}`", path.display()))?;
    anyhow::ensure!(
        metadata.file_type().is_file(),
        "`{}` is not a regular file",
        path.display()
    );

    // SAFETY: `geteuid` cannot fail and has no preconditions.
    let euid = unsafe { libc::geteuid() };
    if metadata.uid() != euid {
        std::os::unix::fs::chown(path, Some(euid), None).with_context(|| {
            format!(
                "`{}` belongs to another user and cannot be taken over",
                path.display()
            )
        })?;
    }

    if metadata.mode() & 0o077 != 0 {
        tracing::info!(path = %path.display(), "Removing access to the device key for other users");

        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).with_context(
            || format!("Failed to restrict the permissions of `{}`", path.display()),
        )?;
    }

    Ok(())
}
