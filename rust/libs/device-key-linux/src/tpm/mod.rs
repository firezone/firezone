//! The device key in a TPM 2.0, reached through a TPM device file such as the kernel's resource
//! manager at `/dev/tpmrm0`, and saved as the blob the TPM handed out.
//!
//! The commands are marshalled with `tpm2-protocol`, which is pure Rust, so no TPM library has to
//! be linked or installed and static builds stay static.
//!
//! The key is a child of the storage primary key of the owner hierarchy. That primary key is
//! derived from the TPM's owner seed, so it is recreated on every load rather than persisted.
//! The TPM hands out the child's private part only encrypted for the primary key, so the key's
//! blob is useless off this TPM. The owner hierarchy and the key have no password.

mod der;
#[cfg(test)]
mod device_tests;
#[cfg(test)]
mod tests;

use std::{
    fmt,
    fs::{File, OpenOptions},
    io::{self, Read as _, Write as _},
    path::{Path, PathBuf},
    sync::{Mutex, PoisonError},
};

use anyhow::{Context as _, ErrorExt as _, Result};
use device_key::{DeviceKey, PublicKey, SignError};
use sha2::{Digest as _, Sha256};

use tpm2_protocol::{
    TpmMarshal as _, TpmUnmarshal as _, TpmWriter,
    basic::TpmHandle,
    constant::TPM_MAX_COMMAND_SIZE,
    data::{
        Tpm2bDigest, Tpm2bEccParameter, Tpm2bPrivate, Tpm2bPublic, Tpm2bSensitiveCreate, TpmAlgId,
        TpmCc, TpmEccCurve, TpmRc, TpmRcBase, TpmRh, TpmSt, TpmaObject, TpmsAuthCommand,
        TpmsEccParms, TpmsEccPoint, TpmsSchemeHash, TpmtEccScheme, TpmtPublic, TpmtSigScheme,
        TpmtSymDefObject, TpmtTkHashcheck, TpmuAsymScheme, TpmuPublicId, TpmuPublicParms,
        TpmuSigScheme, TpmuSignature, TpmuSymKeyBits, TpmuSymMode,
    },
    frame::{
        TpmCreateCommand, TpmCreatePrimaryCommand, TpmCreatePrimaryResponse, TpmCreateResponse,
        TpmFlushContextCommand, TpmFlushContextResponse, TpmFrame, TpmLoadCommand, TpmLoadResponse,
        TpmResponse, TpmSignCommand, TpmSignResponse, TpmUnmarshalBody, tpm_marshal_command,
    },
};

/// The TPM refuses to load the key, as after a TPM clear or for a copy of another TPM's key.
///
/// The key is gone for good. Any other failure leaves the key usable once the TPM is reachable
/// again.
#[derive(Debug, thiserror::Error)]
#[error("The TPM refuses the key")]
pub(super) struct Refused;

pub(super) struct TpmKey {
    tpm: Box<dyn Connect>,
    private: Tpm2bPrivate,
    public: Tpm2bPublic,
    blob: Vec<u8>,
    public_key: PublicKey,
    /// Kept open because closing the connection to the resource manager flushes the key.
    ///
    /// Behind a [`Mutex`] because [`DeviceKey::sign`] takes `&self`.
    loaded: Mutex<Loaded>,
}

impl TpmKey {
    /// Loads the key saved at `file` into the TPM at `device`.
    ///
    /// # Errors
    ///
    /// Returns an error that carries [`Refused`] if this TPM will never load the key, and another
    /// error if the file is malformed or the TPM cannot be used.
    pub(super) fn load(device: &Path, file: &Path) -> Result<Self> {
        let blob = std::fs::read(file)
            .with_context(|| format!("Failed to read the device key from `{}`", file.display()))?;
        let key = Self::load_with(Box::new(Device(device.to_owned())), &blob)
            .with_context(|| format!("Failed to load the device key from `{}`", file.display()))?;

        Ok(key)
    }

    /// Creates a new key in the TPM at `device` and saves it at `file`.
    pub(super) fn create(device: &Path, file: &Path) -> Result<Self> {
        let key = Self::create_with(Box::new(Device(device.to_owned())))?;
        atomicfs::write(file, &key.blob)
            .with_context(|| format!("Failed to save the device key to `{}`", file.display()))?;

        Ok(key)
    }

    /// Signs the SHA-256 digest of `message` and returns the DER-encoded ECDSA signature.
    ///
    /// A failed signature loads the key again on a new connection, as the TPM may have been reset
    /// since it was loaded, so that the next signature can succeed.
    fn sign_message(&self, message: &[u8]) -> Result<Vec<u8>> {
        let raw = self.sign_digest(&Sha256::digest(message))?;
        let signature = der::ecdsa_signature(&raw)?;

        Ok(signature)
    }

    fn create_with(tpm: Box<dyn Connect>) -> Result<Self> {
        let mut connection = tpm.connect()?;
        let (private, public) = create_key(connection.as_mut())?;
        let blob = key_blob(&private, &public)?;
        let public_key = PublicKey::try_from(ecc_point(&public.inner)?.as_slice())?;
        let loaded = Loaded::new(connection, &private, &public)?;

        let key = Self {
            tpm,
            private,
            public,
            blob,
            public_key,
            loaded: Mutex::new(loaded),
        };
        key.sign_digest(&[0; 32])
            .context("Failed to sign with the new key")?;

        Ok(key)
    }

    fn load_with(tpm: Box<dyn Connect>, blob: &[u8]) -> Result<Self> {
        let (private, public) = key_parts(blob).context("Failed to read the key blob")?;
        let public_key = PublicKey::try_from(ecc_point(&public.inner)?.as_slice())?;
        let loaded = Loaded::new(tpm.connect()?, &private, &public)?;

        Ok(Self {
            tpm,
            private,
            public,
            blob: blob.to_vec(),
            public_key,
            loaded: Mutex::new(loaded),
        })
    }

    /// Signs a SHA-256 digest and returns the raw `r || s`.
    fn sign_digest(&self, digest: &[u8]) -> Result<Vec<u8>> {
        let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);
        let error = match loaded.sign(digest) {
            Ok(signature) => return Ok(signature),
            Err(e) => e,
        };

        match self.reload() {
            Ok(reloaded) => *loaded = reloaded,
            Err(e) if e.any_is::<Refused>() => return Err(e),
            Err(e) => tracing::debug!("Failed to load the key again: {e:#}"),
        }

        Err(error)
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

impl DeviceKey for TpmKey {
    fn public_key(&self) -> PublicKey {
        self.public_key
    }

    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, SignError> {
        let signature = match self.sign_message(message) {
            Ok(signature) => signature,
            Err(e) if e.any_is::<Refused>() => {
                return Err(SignError::Permanent(format!("{e:#}")));
            }
            Err(e) => return Err(SignError::Transient(format!("{e:#}"))),
        };

        Ok(signature)
    }
}
trait Connect: Send + Sync {
    fn connect(&self) -> Result<Box<dyn Transport>>;
}

trait Transport: Send {
    fn transact(&mut self, command: &[u8]) -> io::Result<Vec<u8>>;
}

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
        let mut response = vec![0; TPM_MAX_COMMAND_SIZE + 1];
        let read = self.0.read(&mut response)?;
        response.truncate(read);

        Ok(response)
    }
}

/// A key loaded into the TPM over a connection that stays open.
struct Loaded {
    connection: Box<dyn Transport>,
    handle: TpmHandle,
}

impl Loaded {
    fn new(
        mut connection: Box<dyn Transport>,
        private: &Tpm2bPrivate,
        public: &Tpm2bPublic,
    ) -> Result<Self> {
        let handle = load_key(connection.as_mut(), private, public)?;

        Ok(Self { connection, handle })
    }

    fn sign(&mut self, digest: &[u8]) -> Result<Vec<u8>> {
        let response: TpmSignResponse = execute(
            self.connection.as_mut(),
            &TpmSignCommand {
                handles: [self.handle],
                digest: Tpm2bDigest::try_from(digest)?,
                in_scheme: TpmtSigScheme {
                    scheme: TpmAlgId::Ecdsa,
                    details: TpmuSigScheme::Hash(TpmsSchemeHash {
                        hash_alg: TpmAlgId::Sha256,
                    }),
                },
                // A null ticket: only restricted keys need proof that the TPM computed the digest.
                validation: TpmtTkHashcheck {
                    tag: TpmSt::HashCheck,
                    hierarchy: TpmRh::Null,
                    digest: Tpm2bDigest::default(),
                },
            },
        )?;

        let TpmuSignature::Ecdsa(signature) = response.signature.signature else {
            anyhow::bail!("The TPM signed with another scheme");
        };
        if signature.hash != TpmAlgId::Sha256 {
            anyhow::bail!("The TPM signed with another hash");
        }

        Ok([
            left_pad(&signature.signature_r)?,
            left_pad(&signature.signature_s)?,
        ]
        .concat())
    }
}

impl Drop for Loaded {
    fn drop(&mut self) {
        if let Err(e) = flush(self.connection.as_mut(), self.handle) {
            tracing::debug!("Failed to flush the key: {e:#}");
        }
    }
}

/// Creates a key under a fresh storage primary key and flushes the primary key on every path.
fn create_key(tpm: &mut dyn Transport) -> Result<(Tpm2bPrivate, Tpm2bPublic)> {
    let primary = create_primary(tpm)?;
    let created = execute::<_, TpmCreateResponse>(
        tpm,
        &TpmCreateCommand {
            handles: [primary],
            in_sensitive: Tpm2bSensitiveCreate::default(),
            in_public: Tpm2bPublic {
                inner: signing_key_template(),
            },
            outside_info: Default::default(),
            creation_pcr: Default::default(),
        },
    );
    let flushed = flush(tpm, primary);

    let created = created?;
    flushed?;

    Ok((created.out_private, created.out_public))
}

/// Loads a key under a fresh storage primary key and flushes the primary key on every path.
fn load_key(
    tpm: &mut dyn Transport,
    private: &Tpm2bPrivate,
    public: &Tpm2bPublic,
) -> Result<TpmHandle> {
    let primary = create_primary(tpm)?;
    let loaded = execute::<_, TpmLoadResponse>(
        tpm,
        &TpmLoadCommand {
            handles: [primary],
            in_private: *private,
            in_public: public.clone(),
        },
    );
    let flushed = flush(tpm, primary);

    let [handle] = loaded?.handles;
    let Err(e) = flushed else {
        return Ok(handle);
    };

    if let Err(flush_error) = flush(tpm, handle) {
        tracing::debug!("Failed to flush the key: {flush_error:#}");
    }

    Err(e)
}

fn create_primary(tpm: &mut dyn Transport) -> Result<TpmHandle> {
    let response: TpmCreatePrimaryResponse = execute(
        tpm,
        &TpmCreatePrimaryCommand {
            handles: [TpmHandle::new(TpmRh::Owner.value())],
            in_sensitive: Tpm2bSensitiveCreate::default(),
            in_public: Tpm2bPublic {
                inner: storage_primary_template()?,
            },
            outside_info: Default::default(),
            creation_pcr: Default::default(),
        },
    )?;
    let [handle] = response.handles;

    Ok(handle)
}

fn flush(tpm: &mut dyn Transport, handle: TpmHandle) -> Result<()> {
    execute::<_, TpmFlushContextResponse>(
        tpm,
        &TpmFlushContextCommand {
            handles: [],
            flush_handle: handle,
        },
    )?;

    Ok(())
}

/// Sends `command`, authorizing each of its handles with its empty password, and reads the
/// response.
fn execute<C, R>(tpm: &mut dyn Transport, command: &C) -> Result<R>
where
    C: TpmFrame,
    R: TpmUnmarshalBody,
{
    let code = command.cc();
    let password = TpmsAuthCommand {
        session_handle: TpmHandle::new(TpmRh::Pw.value()),
        ..Default::default()
    };
    let sessions = vec![password; command.handles()];
    let tag = if sessions.is_empty() {
        TpmSt::NoSessions
    } else {
        TpmSt::Sessions
    };

    let mut request = vec![0; TPM_MAX_COMMAND_SIZE];
    let mut writer = TpmWriter::new(&mut request);
    tpm_marshal_command(command, tag, &sessions, &mut writer)
        .with_context(|| format!("Failed to marshal {code:?}"))?;
    let len = writer.len();
    request.truncate(len);

    let response = tpm
        .transact(&request)
        .with_context(|| format!("Failed to send {code:?} to the TPM"))?;
    let response = TpmResponse::cast(&response)
        .with_context(|| format!("Failed to read the response to {code:?}"))?;

    match response.rc()? {
        TpmRc::Fmt0(TpmRcBase::Success) => {}
        rc @ TpmRc::Fmt1(_) if code == TpmCc::Load => {
            return Err(
                anyhow::Error::new(Refused).context(format!("The TPM answered Load with {rc}"))
            );
        }
        rc @ (TpmRc::Fmt0(_) | TpmRc::Fmt1(_) | TpmRc::Warn(_)) => {
            anyhow::bail!("The TPM answered {code:?} with {rc}")
        }
    }

    let response = response
        .unmarshal()
        .with_context(|| format!("Failed to read the response to {code:?}"))?;

    Ok(response)
}

/// The template of the owner hierarchy's storage key, from TCG's SRK guidance.
fn storage_primary_template() -> Result<TpmtPublic> {
    Ok(TpmtPublic {
        object_type: TpmAlgId::Ecc,
        name_alg: TpmAlgId::Sha256,
        object_attributes: TpmaObject::FIXED_TPM
            | TpmaObject::FIXED_PARENT
            | TpmaObject::SENSITIVE_DATA_ORIGIN
            | TpmaObject::USER_WITH_AUTH
            | TpmaObject::NO_DA
            | TpmaObject::RESTRICTED
            | TpmaObject::DECRYPT,
        auth_policy: Tpm2bDigest::default(),
        parameters: TpmuPublicParms::Ecc(TpmsEccParms {
            symmetric: TpmtSymDefObject {
                algorithm: TpmAlgId::Aes,
                key_bits: TpmuSymKeyBits::Aes(128.into()),
                mode: TpmuSymMode::Aes(TpmAlgId::Cfb),
            },
            scheme: TpmtEccScheme::default(),
            curve_id: TpmEccCurve::NistP256,
            kdf: Default::default(),
        }),
        unique: TpmuPublicId::Ecc(TpmsEccPoint {
            x: Tpm2bEccParameter::try_from(&[0; 32][..])?,
            y: Tpm2bEccParameter::try_from(&[0; 32][..])?,
        }),
    })
}

/// The template of an unrestricted ECDSA P-256 signing key.
fn signing_key_template() -> TpmtPublic {
    TpmtPublic {
        object_type: TpmAlgId::Ecc,
        name_alg: TpmAlgId::Sha256,
        object_attributes: TpmaObject::FIXED_TPM
            | TpmaObject::FIXED_PARENT
            | TpmaObject::SENSITIVE_DATA_ORIGIN
            | TpmaObject::USER_WITH_AUTH
            | TpmaObject::NO_DA
            | TpmaObject::SIGN_ENCRYPT,
        auth_policy: Tpm2bDigest::default(),
        parameters: TpmuPublicParms::Ecc(TpmsEccParms {
            symmetric: TpmtSymDefObject::default(),
            scheme: TpmtEccScheme {
                scheme: TpmAlgId::Ecdsa,
                details: TpmuAsymScheme::Hash(TpmsSchemeHash {
                    hash_alg: TpmAlgId::Sha256,
                }),
            },
            curve_id: TpmEccCurve::NistP256,
            kdf: Default::default(),
        }),
        unique: TpmuPublicId::Ecc(TpmsEccPoint::default()),
    }
}

/// Returns the blob that holds both parts of a key.
fn key_blob(private: &Tpm2bPrivate, public: &Tpm2bPublic) -> Result<Vec<u8>> {
    let mut blob = vec![0; TPM_MAX_COMMAND_SIZE];
    let mut writer = TpmWriter::new(&mut blob);
    private.marshal(&mut writer)?;
    public.marshal(&mut writer)?;
    let len = writer.len();
    blob.truncate(len);

    Ok(blob)
}

/// Returns the private and the public part of a key from its blob.
fn key_parts(blob: &[u8]) -> Result<(Tpm2bPrivate, Tpm2bPublic)> {
    let (private, rest) = Tpm2bPrivate::unmarshal(blob)?;
    let (public, rest) = Tpm2bPublic::unmarshal(rest)?;
    anyhow::ensure!(rest.is_empty(), "The key blob is longer than the key");

    Ok((private, public))
}

/// Returns the public point of a P-256 key, as `04 || x || y`.
fn ecc_point(public: &TpmtPublic) -> Result<Vec<u8>> {
    let TpmuPublicParms::Ecc(parameters) = &public.parameters else {
        anyhow::bail!("The key is not an ECC key");
    };
    anyhow::ensure!(
        parameters.curve_id == TpmEccCurve::NistP256,
        "The key is not a P-256 key"
    );
    let TpmuPublicId::Ecc(point) = &public.unique else {
        anyhow::bail!("The key is not an ECC key");
    };

    Ok([vec![0x04], left_pad(&point.x)?, left_pad(&point.y)?].concat())
}

/// Pads a P-256 coordinate or signature half to 32 bytes, as the TPM may drop leading zeros.
fn left_pad(value: &[u8]) -> Result<Vec<u8>> {
    let Some(padding) = 32_usize.checked_sub(value.len()) else {
        anyhow::bail!("A P-256 value is longer than 32 bytes");
    };

    Ok([vec![0; padding], value.to_vec()].concat())
}
