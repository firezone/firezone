use std::{
    os::unix::fs::PermissionsExt as _,
    path::{Path, PathBuf},
    sync::Arc,
};

use anyhow::ErrorExt as _;
use ring::signature::{ECDSA_P256_SHA256_ASN1, UnparsedPublicKey};
use rustls::SignatureScheme;
use tempfile::TempDir;
use x509_credential::{DeviceKey, KeyKind};

use super::{
    MACHINE_FILE, Refused, SOFTWARE_KEY_FILE, TPM_KEY_FILE, load_or_create_in, unless_refused,
};

#[test]
fn creates_a_software_key_without_a_tpm() {
    let device = Device::on_machine("machine-a");

    let key = device.load_or_create().expect("a key is created");

    assert_eq!(key.kind(), KeyKind::Software);
    assert!(device.file(SOFTWARE_KEY_FILE).exists());
}

#[test]
fn saves_the_software_key_for_its_owner_only() {
    let device = Device::on_machine("machine-a");

    device.load_or_create().expect("a key is created");

    assert_eq!(device.mode(SOFTWARE_KEY_FILE), 0o600);
}

#[test]
fn signs_with_the_software_key() {
    let device = Device::on_machine("machine-a");
    let key = device.load_or_create().expect("a key is created");

    let signature = key
        .sign(SignatureScheme::ECDSA_NISTP256_SHA256, b"hello")
        .expect("the key signs");

    UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, key.public_point())
        .verify(b"hello", &signature)
        .expect("the signature verifies");
}

#[test]
fn loads_the_same_software_key_again() {
    let device = Device::on_machine("machine-a");
    let created = device.load_or_create().expect("a key is created");

    let loaded = device.load_or_create().expect("the key loads");

    assert_eq!(loaded.public_point(), created.public_point());
}

#[test]
fn removes_access_for_others_to_the_software_key() {
    let device = Device::on_machine("machine-a");
    device.load_or_create().expect("a key is created");
    device.set_mode(SOFTWARE_KEY_FILE, 0o644);

    device.load_or_create().expect("the key loads");

    assert_eq!(device.mode(SOFTWARE_KEY_FILE), 0o600);
}

#[test]
fn replaces_the_software_key_of_another_machine() {
    let device = Device::on_machine("machine-a");
    let created = device.load_or_create().expect("a key is created");
    device.set_machine("machine-b");

    let loaded = device.load_or_create().expect("a new key is created");

    assert_ne!(loaded.public_point(), created.public_point());
}

#[test]
fn keeps_the_new_key_on_the_new_machine() {
    let device = Device::on_machine("machine-a");
    device.load_or_create().expect("a key is created");
    device.set_machine("machine-b");
    let replaced = device.load_or_create().expect("a new key is created");

    let loaded = device.load_or_create().expect("the new key loads");

    assert_eq!(loaded.public_point(), replaced.public_point());
}

#[test]
fn keeps_the_software_key_when_the_machine_id_cannot_be_read() {
    let device = Device::on_machine("machine-a");
    let created = device.load_or_create().expect("a key is created");
    device.remove_machine_id();

    let loaded = device.load_or_create().expect("the key loads");

    assert_eq!(loaded.public_point(), created.public_point());
}

#[test]
fn binds_a_key_created_without_a_machine_id_once_it_can_be_read() {
    let device = Device::without_machine_id();
    let created = device.load_or_create().expect("a key is created");
    device.set_machine("machine-a");
    device.load_or_create().expect("the key loads");
    device.set_machine("machine-b");

    let loaded = device.load_or_create().expect("a new key is created");

    assert_ne!(loaded.public_point(), created.public_point());
}

#[test]
fn records_the_machine_of_a_new_software_key() {
    let device = Device::on_machine("machine-a");

    device.load_or_create().expect("a key is created");

    assert!(device.file(MACHINE_FILE).exists());
}

#[test]
fn a_tpm_key_that_cannot_be_loaded_stops_the_start() {
    let device = Device::on_machine("machine-a");
    std::fs::write(device.file(TPM_KEY_FILE), [0xAA]).expect("the TPM key file is written");

    let error = device
        .load_or_create()
        .expect_err("the TPM key does not load");

    assert!(!error.any_is::<Refused>(), "{error:#}");
    assert!(device.file(TPM_KEY_FILE).exists());
}

#[test]
fn a_refused_tpm_key_is_dropped() {
    let refused = Err(anyhow::Error::new(Refused));

    let key = unless_refused(refused).expect("a refusal is not an error");

    assert!(key.is_none());
}

#[test]
fn other_tpm_errors_are_kept() {
    let busy = Err(anyhow::anyhow!("The TPM is busy"));

    let error = unless_refused(busy).expect_err("the error is kept");

    assert_eq!(
        format!("{error:#}"),
        "Failed to load the device key into the TPM: The TPM is busy"
    );
}

/// A key directory, a machine ID and a TPM path that does not exist.
struct Device {
    dir: TempDir,
    machine_id: PathBuf,
}

impl Device {
    fn on_machine(id: &str) -> Self {
        let device = Self::without_machine_id();
        device.set_machine(id);

        device
    }

    fn without_machine_id() -> Self {
        let dir = tempfile::tempdir().expect("a temporary directory");
        let machine_id = dir.path().join("machine-id");

        Self { dir, machine_id }
    }

    fn load_or_create(&self) -> anyhow::Result<Arc<dyn DeviceKey>> {
        let key = load_or_create_in(
            self.dir.path(),
            &self.dir.path().join("no-tpm"),
            &self.machine_id,
        )?;

        Ok(key)
    }

    fn file(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn set_machine(&self, id: &str) {
        std::fs::write(&self.machine_id, format!("{id}\n")).expect("the machine ID is written");
    }

    fn remove_machine_id(&self) {
        std::fs::remove_file(&self.machine_id).expect("the machine ID is removed");
    }

    fn mode(&self, name: &str) -> u32 {
        mode(&self.file(name))
    }

    fn set_mode(&self, name: &str, mode: u32) {
        std::fs::set_permissions(self.file(name), std::fs::Permissions::from_mode(mode))
            .expect("the mode is set");
    }
}

fn mode(file: &Path) -> u32 {
    std::fs::metadata(file)
        .expect("the file exists")
        .permissions()
        .mode()
        & 0o777
}
