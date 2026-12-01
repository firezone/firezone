//! A P-256 device key in the TPM, reached through the kernel's resource manager.
//!
//! The commands are marshalled here, so no TPM library has to be linked or installed and the
//! static builds stay static.
//!
//! The key is a child of the storage primary key of the owner hierarchy. That primary key is
//! derived from the TPM's owner seed, so it is recreated on every load rather than persisted.
//! The TPM hands out the child's private part only encrypted for the primary key, so the file
//! that holds it is useless off this TPM. The owner hierarchy and the key have no password.

mod codec;
#[cfg(test)]
mod tests;

use std::{
    fmt,
    fs::{File, OpenOptions},
    io::{self, Read as _, Write as _},
    path::{Path, PathBuf},
    sync::{Mutex, PoisonError},
};

use anyhow::{Context as _, Result};
use rustls::SignatureScheme;
use sha2::{Digest as _, Sha256};
use x509_credential::{DeviceKey, KeyKind, PrivateKey, SigningError};

use crate::sign;
use codec::{CommandCode, Fault, Request};

/// The TPM refuses to load the saved device key, as after a TPM clear or for a copy of another
/// machine's key file.
///
/// The key is gone for good, so the device has to make a new one. Any other failure leaves the
/// key usable once the TPM is reachable again.
#[derive(Debug, thiserror::Error)]
#[error("The TPM refuses the device key")]
pub struct Refused;

/// A P-256 signing key held by the TPM.
pub struct TpmKey {
    tpm: Box<dyn Connect>,
    private: Vec<u8>,
    public: Vec<u8>,
    point: Vec<u8>,
    /// Kept open because closing the connection to the resource manager flushes the key.
    loaded: Mutex<Loaded>,
}

impl TpmKey {
    /// Creates a new key in the TPM at `device` and saves it at `file`.
    ///
    /// # Errors
    ///
    /// Returns an error if the TPM cannot be opened, cannot create or use the key, or if the key
    /// cannot be saved.
    pub fn create(device: &Path, file: &Path) -> Result<Self> {
        let key = Self::create_with(Box::new(Device(device.to_owned())), file)?;

        Ok(key)
    }

    /// Loads the key saved at `file` into the TPM at `device`.
    ///
    /// # Errors
    ///
    /// Returns an error that carries [`Refused`] if this TPM will never load the key, and another
    /// error if the file cannot be read or the TPM cannot be used.
    pub fn load(device: &Path, file: &Path) -> Result<Self> {
        let key = Self::load_with(Box::new(Device(device.to_owned())), file)?;

        Ok(key)
    }

    fn create_with(tpm: Box<dyn Connect>, file: &Path) -> Result<Self> {
        let mut connection = tpm.connect()?;
        let (private, public) = create_key(connection.as_mut())?;
        let point = codec::ecc_point(&public)?;
        let loaded = Loaded::new(connection, &private, &public)?;

        let key = Self {
            tpm,
            private,
            public,
            point,
            loaded: Mutex::new(loaded),
        };
        key.sign_digest(&[0; 32])
            .context("Failed to sign with the new device key")?;

        atomicfs::write(file, codec::key_blob(&key.private, &key.public))
            .with_context(|| format!("Failed to save the device key to `{}`", file.display()))?;

        Ok(key)
    }

    fn load_with(tpm: Box<dyn Connect>, file: &Path) -> Result<Self> {
        let blob = std::fs::read(file)
            .with_context(|| format!("Failed to read the device key from `{}`", file.display()))?;
        let (private, public) = codec::key_parts(&blob)
            .with_context(|| format!("Failed to read the device key from `{}`", file.display()))?;
        let point = codec::ecc_point(&public)?;
        let loaded = Loaded::new(tpm.connect()?, &private, &public)?;

        Ok(Self {
            tpm,
            private,
            public,
            point,
            loaded: Mutex::new(loaded),
        })
    }

    /// Signs a SHA-256 digest and returns the raw `r || s`.
    ///
    /// A failed signature loads the key again on a new connection, as the TPM may have been reset
    /// since it was loaded, so that the next signature can succeed.
    fn sign_digest(&self, digest: &[u8]) -> Result<Vec<u8>> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        let signed = loaded.sign(digest);

        if signed.is_err() {
            match self.reload() {
                Ok(reloaded) => *loaded = reloaded,
                Err(e) => tracing::debug!("Failed to load the device key again: {e:#}"),
            }
        }

        let signature = signed?;

        Ok(signature)
    }

    fn reload(&self) -> Result<Loaded> {
        let loaded = Loaded::new(self.tpm.connect()?, &self.private, &self.public)?;

        Ok(loaded)
    }
}

impl fmt::Debug for TpmKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TpmKey").finish_non_exhaustive()
    }
}

impl PrivateKey for TpmKey {
    fn supported_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }

    fn algorithm(&self) -> rustls::SignatureAlgorithm {
        rustls::SignatureAlgorithm::ECDSA
    }

    fn sign(&self, scheme: SignatureScheme, message: &[u8]) -> Result<Vec<u8>, SigningError> {
        if scheme != SignatureScheme::ECDSA_NISTP256_SHA256 {
            return Err(SigningError::UnsupportedScheme(scheme));
        }

        let raw = self
            .sign_digest(&Sha256::digest(message))
            .map_err(|e| SigningError::Keystore(format!("{e:#}")))?;
        let signature = sign::der_encode_ecdsa_signature(&raw)?;

        Ok(signature)
    }
}

impl DeviceKey for TpmKey {
    fn kind(&self) -> KeyKind {
        KeyKind::Hardware
    }

    fn public_point(&self) -> &[u8] {
        &self.point
    }
}

/// Opens connections to a TPM.
trait Connect: Send + Sync {
    fn connect(&self) -> Result<Box<dyn Transport>>;
}

/// Sends one command to a TPM and returns its response.
trait Transport: Send {
    fn transact(&mut self, command: &[u8]) -> io::Result<Vec<u8>>;
}

/// A TPM device such as `/dev/tpmrm0`.
struct Device(PathBuf);

impl Connect for Device {
    fn connect(&self) -> Result<Box<dyn Transport>> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&self.0)
            .with_context(|| format!("Failed to open `{}`", self.0.display()))?;

        Ok(Box::new(DeviceFile(file)))
    }
}

struct DeviceFile(File);

impl Transport for DeviceFile {
    fn transact(&mut self, command: &[u8]) -> io::Result<Vec<u8>> {
        self.0.write_all(command)?;

        // The device answers each command with its whole response in one read. One byte more
        // than the limit tells an oversized response apart from one that fits exactly.
        let mut response = vec![0; codec::MAX_RESPONSE + 1];
        let read = self.0.read(&mut response)?;
        response.truncate(read);

        Ok(response)
    }
}

/// A key loaded into the TPM over a connection that stays open.
struct Loaded {
    connection: Box<dyn Transport>,
    handle: u32,
}

impl Loaded {
    fn new(mut connection: Box<dyn Transport>, private: &[u8], public: &[u8]) -> Result<Self> {
        let handle = load_key(connection.as_mut(), private, public)?;

        Ok(Self { connection, handle })
    }

    fn sign(&mut self, digest: &[u8]) -> Result<Vec<u8>> {
        let response = execute(
            self.connection.as_mut(),
            Request::Sign {
                key: self.handle,
                digest,
            },
        )?;
        let signature = codec::signature(&response)?;

        Ok(signature)
    }
}

impl Drop for Loaded {
    fn drop(&mut self) {
        if let Err(e) = flush(self.connection.as_mut(), self.handle) {
            tracing::debug!("Failed to flush the device key: {e:#}");
        }
    }
}

/// Creates a key under a fresh storage primary key and flushes the primary key on every path.
fn create_key(tpm: &mut dyn Transport) -> Result<(Vec<u8>, Vec<u8>)> {
    let primary = create_primary(tpm)?;
    let created = execute(tpm, Request::Create { parent: primary })
        .and_then(|response| Ok(codec::created_key(&response)?));
    let flushed = flush(tpm, primary);

    let key = created?;
    flushed?;

    Ok(key)
}

/// Loads a key under a fresh storage primary key and flushes the primary key on every path.
fn load_key(tpm: &mut dyn Transport, private: &[u8], public: &[u8]) -> Result<u32> {
    let primary = create_primary(tpm)?;
    let loaded = execute(
        tpm,
        Request::Load {
            parent: primary,
            private,
            public,
        },
    )
    .and_then(|response| Ok(codec::loaded_handle(&response)?));
    let flushed = flush(tpm, primary);

    let handle = loaded?;
    if let Err(e) = flushed {
        if let Err(e) = flush(tpm, handle) {
            tracing::debug!("Failed to flush the device key: {e:#}");
        }

        return Err(e);
    }

    Ok(handle)
}

fn create_primary(tpm: &mut dyn Transport) -> Result<u32> {
    let response = execute(tpm, Request::CreatePrimary)?;
    let handle = codec::loaded_handle(&response)?;

    Ok(handle)
}

fn flush(tpm: &mut dyn Transport, handle: u32) -> Result<()> {
    execute(tpm, Request::FlushContext { handle })?;

    Ok(())
}

/// Sends `request` and returns what follows the header of its response.
fn execute(tpm: &mut dyn Transport, request: Request) -> Result<Vec<u8>> {
    let command = request.code();
    let response = tpm
        .transact(&request.encode())
        .with_context(|| format!("Failed to send {command:?} to the TPM"))?;

    let rest = match request.response(&response) {
        Ok(rest) => rest.to_vec(),
        Err(codec::Error::Response {
            command: CommandCode::Load,
            code,
        }) if codec::fault(code) == Fault::Argument => {
            return Err(anyhow::Error::new(Refused).context(format!(
                "The TPM answered Load with response code {code:#x}"
            )));
        }
        Err(e @ codec::Error::Response { .. }) => return Err(e.into()),
        Err(e @ codec::Error::Malformed(_)) => {
            return Err(anyhow::Error::new(e)
                .context(format!("Failed to read the response to {command:?}")));
        }
    };

    Ok(rest)
}
