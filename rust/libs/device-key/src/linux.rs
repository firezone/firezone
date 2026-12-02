use std::{fs, path::Path, sync::Arc};

use anyhow::{Context as _, ErrorExt as _, Result};

use crate::DeviceKey;
use crate::tpm::{Refused, TpmKey};

const TPM: &str = "/dev/tpmrm0";

/// The TPM-wrapped key. The TPM decrypts it only for itself, so the file holds no secret.
const TPM_KEY_FILE: &str = "device-key.tpm";

pub(super) fn load_or_create(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    let tpm = Path::new(TPM);
    let tpm_file = dir.join(TPM_KEY_FILE);

    if tpm_file.exists() {
        match TpmKey::load(tpm, &tpm_file) {
            Ok(key) => return Ok(Some(Arc::new(key))),
            Err(e) if e.any_is::<Refused>() => {
                tracing::warn!("The TPM no longer accepts the device key: {e:#}");

                fs::remove_file(&tpm_file)
                    .with_context(|| format!("Failed to remove `{}`", tpm_file.display()))?;
            }
            Err(e) => return Err(e.context("Failed to load the device key into the TPM")),
        }
    }

    let key = TpmKey::create(tpm, &tpm_file)?;
    tracing::info!("Created the device key in the TPM");

    Ok(Some(Arc::new(key)))
}
