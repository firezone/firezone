//! The machine a software device key was created on.
//!
//! A software key is copied with the disk, as into a cloned VM. Both the `MachineGuid` and the
//! SMBIOS system UUID that the hypervisor gives each VM identify the machine, so a change of
//! either one means the key is a copy.

use std::{fs, io, path::Path};

use anyhow::{Context as _, Result};
use sha2::{Digest as _, Sha256};

/// The hashed identity of a machine.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Fingerprint {
    machine_guid: [u8; 32],
    /// `None` where the firmware reports no UUID, which some boards do.
    smbios_uuid: Option<[u8; 32]>,
}

impl Fingerprint {
    pub(super) fn new(machine_guid: &str, smbios_uuid: Option<[u8; 16]>) -> Self {
        Self {
            machine_guid: Sha256::digest(machine_guid.trim()).into(),
            smbios_uuid: smbios_uuid.map(|uuid| Sha256::digest(uuid).into()),
        }
    }

    fn is_same_machine(&self, recorded: &Self) -> bool {
        if self.machine_guid != recorded.machine_guid {
            return false;
        }

        match (self.smbios_uuid, recorded.smbios_uuid) {
            (Some(current), Some(recorded)) => current == recorded,
            (Some(_), None) => true,
            (None, Some(_)) => true,
            (None, None) => true,
        }
    }

    fn to_bytes(&self) -> Vec<u8> {
        let mut bytes = self.machine_guid.to_vec();
        bytes.extend(self.smbios_uuid.iter().flatten());

        bytes
    }

    fn from_bytes(bytes: &[u8]) -> Option<Self> {
        let (machine_guid, smbios_uuid) = match bytes.len() {
            32 => (bytes, None),
            64 => {
                let (machine_guid, smbios_uuid) = bytes.split_at(32);

                (machine_guid, Some(smbios_uuid.try_into().ok()?))
            }
            _ => return None,
        };

        Some(Self {
            machine_guid: machine_guid.try_into().ok()?,
            smbios_uuid,
        })
    }
}

/// Where the software key was created, compared with the machine it runs on now.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Machine {
    Same,
    /// A copy, for example in a cloned VM image.
    Other,
    /// The key was created while the machine could not be identified.
    Unrecorded(Fingerprint),
    /// The machine cannot be identified now, so the key is kept.
    Unknown,
}

pub(super) fn machine_of_key(machine_file: &Path, current: Result<Fingerprint>) -> Result<Machine> {
    let current = match current {
        Ok(current) => current,
        Err(e) => {
            tracing::debug!("Failed to identify the machine: {e:#}");

            return Ok(Machine::Unknown);
        }
    };

    let recorded = match fs::read(machine_file) {
        Ok(recorded) => recorded,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Machine::Unrecorded(current)),
        Err(e) => {
            return Err(e).with_context(|| format!("Failed to read `{}`", machine_file.display()));
        }
    };

    let Some(recorded) = Fingerprint::from_bytes(&recorded) else {
        return Ok(Machine::Other);
    };

    if !current.is_same_machine(&recorded) {
        return Ok(Machine::Other);
    }

    Ok(Machine::Same)
}

pub(super) fn record(machine_file: &Path, machine: &Fingerprint) -> Result<()> {
    atomicfs::write(machine_file, machine.to_bytes())
        .with_context(|| format!("Failed to save `{}`", machine_file.display()))?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use tempfile::TempDir;

    use super::*;

    const UUID_A: [u8; 16] = [1; 16];
    const UUID_B: [u8; 16] = [2; 16];

    #[test]
    fn the_same_machine_is_the_same() {
        let dir = recorded(&Fingerprint::new("guid-a", Some(UUID_A)));

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-a", Some(UUID_A))));

        assert_eq!(machine.expect("the machine is compared"), Machine::Same);
    }

    #[test]
    fn another_machine_guid_is_another_machine() {
        let dir = recorded(&Fingerprint::new("guid-a", Some(UUID_A)));

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-b", Some(UUID_A))));

        assert_eq!(machine.expect("the machine is compared"), Machine::Other);
    }

    #[test]
    fn another_smbios_uuid_is_another_machine() {
        let dir = recorded(&Fingerprint::new("guid-a", Some(UUID_A)));

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-a", Some(UUID_B))));

        assert_eq!(machine.expect("the machine is compared"), Machine::Other);
    }

    #[test]
    fn a_uuid_missing_now_is_ignored() {
        let dir = recorded(&Fingerprint::new("guid-a", Some(UUID_A)));

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-a", None)));

        assert_eq!(machine.expect("the machine is compared"), Machine::Same);
    }

    #[test]
    fn a_uuid_missing_when_recorded_is_ignored() {
        let dir = recorded(&Fingerprint::new("guid-a", None));

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-a", Some(UUID_A))));

        assert_eq!(machine.expect("the machine is compared"), Machine::Same);
    }

    #[test]
    fn a_key_without_a_record_is_unrecorded() {
        let dir = TempDir::new().expect("a temporary directory");
        let current = Fingerprint::new("guid-a", Some(UUID_A));

        let machine = machine_of_key(&file(&dir), Ok(current.clone()));

        assert_eq!(
            machine.expect("the machine is compared"),
            Machine::Unrecorded(current)
        );
    }

    #[test]
    fn an_unidentified_machine_keeps_the_key() {
        let dir = recorded(&Fingerprint::new("guid-a", Some(UUID_A)));

        let machine = machine_of_key(&file(&dir), Err(anyhow::anyhow!("no MachineGuid")));

        assert_eq!(machine.expect("the machine is compared"), Machine::Unknown);
    }

    #[test]
    fn an_unreadable_record_is_another_machine() {
        let dir = TempDir::new().expect("a temporary directory");
        fs::write(file(&dir), b"garbage").expect("the record is written");

        let machine = machine_of_key(&file(&dir), Ok(Fingerprint::new("guid-a", Some(UUID_A))));

        assert_eq!(machine.expect("the machine is compared"), Machine::Other);
    }

    fn recorded(machine: &Fingerprint) -> TempDir {
        let dir = TempDir::new().expect("a temporary directory");
        record(&file(&dir), machine).expect("the machine is recorded");

        dir
    }

    fn file(dir: &TempDir) -> std::path::PathBuf {
        dir.path().join("device-key.machine")
    }
}
