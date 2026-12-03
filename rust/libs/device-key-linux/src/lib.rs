//! Keeps the device key of a Linux machine.
//!
//! Where the service can open the TPM, the key is created in it. Otherwise it is a software key
//! that only the service can use, bound to the machine it was created on.

#![cfg(target_os = "linux")]

mod software;
#[cfg(test)]
mod tests;
mod tpm;

use std::{
    fs,
    os::unix::fs::{MetadataExt as _, PermissionsExt as _},
    path::Path,
    sync::Arc,
};

use anyhow::{Context as _, ErrorExt as _, Result};
use device_key::DeviceKey;
use sha2::{Digest as _, Sha256};
use software::SoftwareKey;
use tpm::TpmKey;

const TPM: &str = "/dev/tpmrm0";
const MACHINE_ID: &str = "/etc/machine-id";

/// The TPM-wrapped key. The TPM decrypts it only for itself, so the file holds no secret.
const TPM_KEY_FILE: &str = "device-key.tpm";
const SOFTWARE_KEY_FILE: &str = "device-key.p8";
/// The machine the software key was created on, so that a copy in a cloned image is replaced.
///
/// It holds a SHA-256 of the machine ID, which `machine-id(5)` asks to keep confidential.
const MACHINE_FILE: &str = "device-key.machine";

/// Loads the device key from `dir`, or creates it there.
///
/// `dir` must exist, and only the service should be able to write to it.
///
/// # Errors
///
/// Returns an error if the key cannot be loaded or saved. The device must not start without its
/// key.
pub fn load_or_create(dir: &Path) -> Result<Arc<dyn DeviceKey>> {
    let key = load_or_create_in(dir, Path::new(TPM), Path::new(MACHINE_ID))?;

    Ok(key)
}

fn load_or_create_in(dir: &Path, tpm: &Path, machine_id: &Path) -> Result<Arc<dyn DeviceKey>> {
    let tpm_file = dir.join(TPM_KEY_FILE);
    let software_file = dir.join(SOFTWARE_KEY_FILE);
    let machine_file = dir.join(MACHINE_FILE);

    if tpm_file.exists() {
        restrict_to_owner(&tpm_file)?;

        match unless_refused(TpmKey::load(tpm, &tpm_file))? {
            Some(key) => {
                tracing::info!("Loaded the device key into the TPM");

                return Ok(Arc::new(key));
            }
            None => remove(&tpm_file)?,
        }
    }

    if software_file.exists() {
        match machine_of_software_key(&machine_file, machine_id)? {
            Machine::Same => return load_software_key(&software_file),
            Machine::Unknown => return load_software_key(&software_file),
            Machine::Unrecorded(current) => {
                let key = load_software_key(&software_file)?;
                record_machine(&machine_file, &current)?;

                return Ok(key);
            }
            Machine::Other => {
                tracing::info!("The device key was created on another machine");

                remove(&software_file)?;
                remove(&machine_file)?;
            }
        }
    }

    let tpm_error = match TpmKey::create(tpm, &tpm_file) {
        Ok(key) => {
            tracing::info!("Created the device key in the TPM");

            return Ok(Arc::new(key));
        }
        Err(e) => e,
    };

    let key = SoftwareKey::create(&software_file)?;
    match current_machine(machine_id) {
        Ok(current) => record_machine(&machine_file, &current)?,
        Err(e) => tracing::debug!("Failed to read the machine ID: {e:#}"),
    }
    tracing::info!("Created a software device key, the TPM cannot be used: {tpm_error:#}");

    Ok(Arc::new(key))
}

/// Where the software key was created, compared with the machine it runs on now.
enum Machine {
    Same,
    /// A copy, for example in a cloned VM image.
    Other,
    /// The key was created while the machine ID could not be read.
    Unrecorded([u8; 32]),
    /// The machine ID cannot be read now, so the key is kept.
    Unknown,
}

/// Returns the saved key, or `None` when the TPM refuses it for good.
fn unless_refused(loaded: Result<TpmKey>) -> Result<Option<TpmKey>> {
    let key = match loaded {
        Ok(key) => Some(key),
        Err(e) if e.any_is::<tpm::Refused>() => {
            tracing::warn!("The TPM no longer accepts the device key: {e:#}");

            None
        }
        Err(e) => return Err(e.context("Failed to load the device key into the TPM")),
    };

    Ok(key)
}

fn machine_of_software_key(machine_file: &Path, machine_id: &Path) -> Result<Machine> {
    let current = match current_machine(machine_id) {
        Ok(current) => current,
        Err(e) => {
            tracing::debug!("Failed to read the machine ID: {e:#}");

            return Ok(Machine::Unknown);
        }
    };

    let recorded = match fs::read(machine_file) {
        Ok(recorded) => recorded,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(Machine::Unrecorded(current));
        }
        Err(e) => {
            return Err(e).with_context(|| format!("Failed to read `{}`", machine_file.display()));
        }
    };

    if recorded != current {
        return Ok(Machine::Other);
    }

    Ok(Machine::Same)
}

fn current_machine(machine_id: &Path) -> Result<[u8; 32]> {
    let id = fs::read_to_string(machine_id)
        .with_context(|| format!("Failed to read `{}`", machine_id.display()))?;

    Ok(Sha256::digest(id.trim()).into())
}

fn record_machine(machine_file: &Path, machine: &[u8; 32]) -> Result<()> {
    atomicfs::write(machine_file, machine)
        .with_context(|| format!("Failed to save `{}`", machine_file.display()))?;

    Ok(())
}

fn load_software_key(file: &Path) -> Result<Arc<dyn DeviceKey>> {
    let key = SoftwareKey::load(file)?;
    tracing::info!("Loaded the software device key");

    Ok(Arc::new(key))
}

fn remove(file: &Path) -> Result<()> {
    match fs::remove_file(file) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(e).with_context(|| format!("Failed to remove `{}`", file.display()));
        }
    }

    Ok(())
}

/// Makes sure that only the owner of `file` can read it, removing any access for the group or
/// others.
fn restrict_to_owner(file: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(file)
        .with_context(|| format!("Failed to read the metadata of `{}`", file.display()))?;
    anyhow::ensure!(
        metadata.file_type().is_file(),
        "`{}` is not a regular file",
        file.display()
    );

    if metadata.mode() & 0o077 == 0 {
        return Ok(());
    }

    tracing::info!(file = %file.display(), "Removing access to the device key for other users");

    fs::set_permissions(file, fs::Permissions::from_mode(0o600))
        .with_context(|| format!("Failed to restrict the permissions of `{}`", file.display()))?;

    Ok(())
}
