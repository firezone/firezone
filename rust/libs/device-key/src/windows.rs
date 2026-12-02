mod cng_key;
mod machine;

use std::{fs, io, path::Path, sync::Arc};

use anyhow::{Context as _, Result};
use smbioslib::{SMBiosSystemInformation, SystemUuidData};
use winreg::{
    RegKey,
    enums::{HKEY_LOCAL_MACHINE, KEY_READ, KEY_WOW64_64KEY},
};

use crate::{DeviceKey, KeyKind};
use cng_key::CngKey;
use machine::{Fingerprint, Machine};

/// The machine the software key was created on, so that a copy in a cloned image is replaced.
const MACHINE_FILE: &str = "device-key.machine";

pub(super) fn load_or_create(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    let key = load_or_create_in(&dir.join(MACHINE_FILE))?;

    Ok(Some(Arc::new(key)))
}

fn load_or_create_in(machine_file: &Path) -> Result<CngKey> {
    let Some(key) = cng_key::open()? else {
        let key = create(machine_file)?;

        return Ok(key);
    };

    match key.kind() {
        KeyKind::Hardware => return Ok(key),
        KeyKind::Software => {}
    }

    let key = match machine::machine_of_key(machine_file, current_machine())? {
        Machine::Same => key,
        Machine::Unknown => key,
        Machine::Unrecorded(current) => {
            machine::record(machine_file, &current)?;

            key
        }
        Machine::Other => {
            tracing::info!("The device key was created on another machine");

            key.delete()?;
            remove(machine_file)?;

            create(machine_file)?
        }
    };

    Ok(key)
}

fn create(machine_file: &Path) -> Result<CngKey> {
    let key = cng_key::create()?;

    match key.kind() {
        KeyKind::Hardware => {}
        KeyKind::Software => match current_machine() {
            Ok(current) => machine::record(machine_file, &current)?,
            Err(e) => tracing::debug!("Failed to identify the machine: {e:#}"),
        },
    }

    Ok(key)
}

fn current_machine() -> Result<Fingerprint> {
    let machine_guid = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey_with_flags(
            r"SOFTWARE\Microsoft\Cryptography",
            KEY_READ | KEY_WOW64_64KEY,
        )
        .and_then(|key| key.get_value::<String, _>("MachineGuid"))
        .context("Failed to read the MachineGuid")?;

    Ok(Fingerprint::new(&machine_guid, smbios_uuid()))
}

/// Returns the SMBIOS system UUID, or `None` if the firmware reports none.
fn smbios_uuid() -> Option<[u8; 16]> {
    let table = match smbioslib::table_load_from_device() {
        Ok(table) => table,
        Err(e) => {
            tracing::debug!("Failed to read the SMBIOS table: {e}");

            return None;
        }
    };

    match table.find_map(|system: SMBiosSystemInformation| system.uuid())? {
        SystemUuidData::Uuid(uuid) => Some(uuid.raw),
        SystemUuidData::IdNotPresent => None,
        SystemUuidData::IdNotPresentButSettable => None,
    }
}

fn remove(file: &Path) -> Result<()> {
    match fs::remove_file(file) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(e).with_context(|| format!("Failed to remove `{}`", file.display()));
        }
    }

    Ok(())
}
