//! Runs the TPM device key against a real TPM device.
//!
//! CI starts a software TPM behind the kernel's vTPM proxy and names its resource manager in
//! `FIREZONE_TEST_TPM_DEVICE`. The test changes the TPM's owner password and clears it, so it
//! must not run against a TPM that holds anything else.

#![cfg(target_os = "linux")]

use std::{
    path::{Path, PathBuf},
    process::Command,
};

use anyhow::ErrorExt as _;
use ring::signature::{ECDSA_P256_SHA256_ASN1, UnparsedPublicKey};
use rustls::SignatureScheme;
use x509_credential::{DeviceKey as _, PrivateKey as _};
use x509_keystore::{Refused, TpmKey};

const FIXED_TPM: u32 = 1 << 1;
const FIXED_PARENT: u32 = 1 << 4;
const SENSITIVE_DATA_ORIGIN: u32 = 1 << 5;
const USER_WITH_AUTH: u32 = 1 << 6;
const NO_DA: u32 = 1 << 10;
const SIGN: u32 = 1 << 18;

#[test]
#[ignore = "needs a disposable TPM in FIREZONE_TEST_TPM_DEVICE"]
fn the_key_works_until_the_tpm_is_cleared() {
    let device = PathBuf::from(
        std::env::var("FIREZONE_TEST_TPM_DEVICE").expect("FIREZONE_TEST_TPM_DEVICE is set"),
    );
    let dir = tempfile::tempdir().expect("a temporary directory");
    let file = dir.path().join("device-key.tpm");

    let created = TpmKey::create(&device, &file).expect("the TPM creates the key");
    assert_signs(&created);
    assert_eq!(
        object_attributes(&file),
        FIXED_TPM | FIXED_PARENT | SENSITIVE_DATA_ORIGIN | USER_WITH_AUTH | NO_DA | SIGN,
        "the key is made in the TPM and can never leave it"
    );
    drop(created);

    let loaded = TpmKey::load(&device, &file).expect("the saved key loads");
    assert_signs(&loaded);
    drop(loaded);

    tpm2(
        &device,
        &["tpm2_changeauth", "-c", "owner", "owner-password"],
    );
    let error = TpmKey::load(&device, &file).expect_err("the owner hierarchy needs a password");
    assert!(!error.any_is::<Refused>(), "{error:#}");

    tpm2(
        &device,
        &["tpm2_changeauth", "-c", "owner", "-p", "owner-password"],
    );
    TpmKey::load(&device, &file).expect("the key loads once the password is gone");

    tpm2(&device, &["tpm2_clear"]);
    let error = TpmKey::load(&device, &file).expect_err("a cleared TPM refuses the key");
    assert!(error.any_is::<Refused>(), "{error:#}");
}

fn assert_signs(key: &TpmKey) {
    let message = b"device certificate request";

    let signature = key
        .sign(SignatureScheme::ECDSA_NISTP256_SHA256, message)
        .expect("the key signs");

    UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, key.public_point())
        .verify(message, &signature)
        .expect("the signature verifies against the public point");
}

/// Reads the attributes from the public area the TPM returned for the key, which the TPM checks
/// against the key's private part on every load.
fn object_attributes(file: &Path) -> u32 {
    let blob = std::fs::read(file).expect("the key file is readable");
    let private_size = usize::from(u16::from_be_bytes([blob[0], blob[1]]));
    let public = &blob[2 + private_size + 2..];

    u32::from_be_bytes([public[4], public[5], public[6], public[7]])
}

fn tpm2(device: &Path, command: &[&str]) {
    let status = Command::new(command[0])
        .args(&command[1..])
        .env("TPM2TOOLS_TCTI", format!("device:{}", device.display()))
        .status()
        .expect("tpm2-tools is installed");

    assert!(status.success(), "{command:?} failed");
}
