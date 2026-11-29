//! A P-256 device key in the TPM, reached through the kernel's resource manager at `/dev/tpmrm0`.
//!
//! The commands are marshalled here, so no TPM library has to be linked or installed: the
//! static builds stay static. Only the five commands the device key needs are implemented; the
//! reference is the TPM 2.0 Library specification, Part 3.
//!
//! The key is a child of the storage primary key of the owner hierarchy. That primary key is
//! derived from the TPM's owner seed, so it is recreated on every load rather than persisted.
//! The TPM hands out the child's private part only encrypted for the primary key, so the file
//! that holds it is useless off this TPM. The owner hierarchy and the key have no password.

use std::{
    fmt,
    fs::{File, OpenOptions},
    io::{self, Read as _, Write as _},
    path::Path,
    sync::{Mutex, PoisonError},
};

use rustls::SignatureScheme;
use sha2::{Digest as _, Sha256};
use x509_credential::{DeviceKey, KeyKind, PrivateKey, SigningError};

use crate::sign;

const DEVICE: &str = "/dev/tpmrm0";

const TPM_ST_NO_SESSIONS: u16 = 0x8001;
const TPM_ST_SESSIONS: u16 = 0x8002;
const TPM_ST_HASHCHECK: u16 = 0x8024;

const TPM_CC_CREATE_PRIMARY: u32 = 0x0000_0131;
const TPM_CC_CREATE: u32 = 0x0000_0153;
const TPM_CC_LOAD: u32 = 0x0000_0157;
const TPM_CC_SIGN: u32 = 0x0000_015D;
const TPM_CC_FLUSH_CONTEXT: u32 = 0x0000_0165;

const TPM_RH_OWNER: u32 = 0x4000_0001;
const TPM_RH_NULL: u32 = 0x4000_0007;
const TPM_RS_PW: u32 = 0x4000_0009;

const TPM_ALG_AES: u16 = 0x0006;
const TPM_ALG_SHA256: u16 = 0x000B;
const TPM_ALG_NULL: u16 = 0x0010;
const TPM_ALG_ECDSA: u16 = 0x0018;
const TPM_ALG_ECC: u16 = 0x0023;
const TPM_ALG_CFB: u16 = 0x0043;
const TPM_ECC_NIST_P256: u16 = 0x0003;

const FIXED_TPM: u32 = 1 << 1;
const FIXED_PARENT: u32 = 1 << 4;
const SENSITIVE_DATA_ORIGIN: u32 = 1 << 5;
const USER_WITH_AUTH: u32 = 1 << 6;
const NO_DA: u32 = 1 << 10;
const RESTRICTED: u32 = 1 << 16;
const DECRYPT: u32 = 1 << 17;
const SIGN: u32 = 1 << 18;

/// The largest response we expect; `TPM2_Create` returns the biggest one, well below this.
const MAX_RESPONSE: usize = 4096;

#[derive(Debug, thiserror::Error)]
pub(crate) enum Error {
    /// The TPM cannot be reached at all, e.g. because there is none or we may not open it.
    #[error("Failed to open `{DEVICE}`: {0}")]
    Device(#[source] io::Error),
    #[error("Failed to talk to the TPM: {0}")]
    Io(#[source] io::Error),
    #[error("The TPM answered {command:#06x} with response code {code:#x}")]
    Response { command: u32, code: u32 },
    #[error("{0}")]
    Malformed(&'static str),
    #[error("Failed to save the device key: {0}")]
    Save(#[source] io::Error),
}

impl Error {
    /// Whether the TPM refused the command for good, rather than asking us to retry.
    ///
    /// Warnings (`TPM_RC_RETRY`, `TPM_RC_YIELDED` and the like) have the format-zero warning bits set.
    pub(crate) fn is_refusal(&self) -> bool {
        matches!(self, Error::Response { code, .. } if code & 0x980 != 0x900)
    }
}

/// A P-256 signing key held by the TPM.
pub(crate) struct TpmKey {
    private: Vec<u8>,
    public: Vec<u8>,
    point: Vec<u8>,
    /// The TPM and the handle of the loaded key, kept open because closing the resource manager's file flushes the key.
    loaded: Mutex<Option<(Tpm, u32)>>,
}

impl TpmKey {
    /// Loads the key saved at `path` into the TPM.
    pub(crate) fn load(path: &Path) -> Result<Self, Error> {
        let blob = std::fs::read(path).map_err(Error::Io)?;
        let mut reader = Reader(&blob);
        let private = reader.tpm2b()?.to_vec();
        let public = reader.tpm2b()?.to_vec();

        let key = Self::new(private, public)?;
        key.load_into_tpm()?;

        Ok(key)
    }

    /// Creates a new key in the TPM and saves it at `path`.
    pub(crate) fn create(path: &Path) -> Result<Self, Error> {
        let mut tpm = Tpm::open()?;
        let primary = tpm.create_primary()?;
        let created = tpm.create(primary);
        tpm.flush(primary)?;
        let (private, public) = created?;

        let mut blob = Vec::new();
        put_tpm2b(&mut blob, &private);
        put_tpm2b(&mut blob, &public);
        atomicfs::write(path, blob).map_err(Error::Save)?;

        let key = Self::new(private, public)?;
        key.load_into_tpm()?;

        // Proves that the TPM signs with the key before we commit to it.
        key.sign_digest(&[0; 32])?;

        Ok(key)
    }

    fn new(private: Vec<u8>, public: Vec<u8>) -> Result<Self, Error> {
        let point = ecc_point(&public)?;

        Ok(Self {
            private,
            public,
            point,
            loaded: Mutex::new(None),
        })
    }

    fn load_into_tpm(&self) -> Result<(), Error> {
        let mut tpm = Tpm::open()?;
        let primary = tpm.create_primary()?;
        let handle = tpm.load(primary, &self.private, &self.public);
        tpm.flush(primary)?;

        *self.loaded.lock().unwrap_or_else(PoisonError::into_inner) = Some((tpm, handle?));

        Ok(())
    }

    /// Signs a SHA-256 digest and returns the raw `r || s`.
    ///
    /// A failed signature drops the TPM connection and is tried once more on a fresh one, as the TPM may have been reset since the key was loaded.
    fn sign_digest(&self, digest: &[u8]) -> Result<Vec<u8>, Error> {
        let mut retried = false;

        loop {
            let result = {
                let mut loaded = self.loaded.lock().unwrap_or_else(PoisonError::into_inner);

                match loaded.as_mut() {
                    Some((tpm, handle)) => {
                        let result = tpm.sign(*handle, digest);
                        if result.is_err() {
                            *loaded = None;
                        }

                        result
                    }
                    None => Err(Error::Malformed("The device key is not loaded")),
                }
            };

            match result {
                Ok(signature) => return Ok(signature),
                Err(e) if retried => return Err(e),
                Err(e) => {
                    tracing::debug!("Failed to sign with the TPM device key: {e}");

                    retried = true;
                    self.load_into_tpm()?;
                }
            }
        }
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
            .map_err(|e| SigningError::Keystore(e.to_string()))?;

        sign::der_encode_ecdsa_signature(&raw)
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

/// An open connection to the TPM resource manager.
///
/// Objects loaded through it live until it is closed.
struct Tpm(File);

impl Tpm {
    fn open() -> Result<Self, Error> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(DEVICE)
            .map_err(Error::Device)?;

        Ok(Self(file))
    }

    /// `TPM2_CreatePrimary` of the owner hierarchy's storage key, with the template of TCG's EK and SRK guidance.
    fn create_primary(&mut self) -> Result<u32, Error> {
        let mut template = Vec::new();
        put_u16(&mut template, TPM_ALG_ECC);
        put_u16(&mut template, TPM_ALG_SHA256);
        put_u32(
            &mut template,
            FIXED_TPM
                | FIXED_PARENT
                | SENSITIVE_DATA_ORIGIN
                | USER_WITH_AUTH
                | NO_DA
                | RESTRICTED
                | DECRYPT,
        );
        put_tpm2b(&mut template, &[]);
        put_u16(&mut template, TPM_ALG_AES);
        put_u16(&mut template, 128);
        put_u16(&mut template, TPM_ALG_CFB);
        put_u16(&mut template, TPM_ALG_NULL);
        put_u16(&mut template, TPM_ECC_NIST_P256);
        put_u16(&mut template, TPM_ALG_NULL);
        put_tpm2b(&mut template, &[0; 32]);
        put_tpm2b(&mut template, &[0; 32]);

        let mut command = Command::with_password_session(TPM_CC_CREATE_PRIMARY, TPM_RH_OWNER);
        command.creation_parameters(&template);

        let response = self.execute(command)?;

        Reader(&response).u32()
    }

    /// `TPM2_Create` of an unrestricted ECDSA P-256 signing key under `parent`.
    ///
    /// Returns the encrypted private part and the public part.
    fn create(&mut self, parent: u32) -> Result<(Vec<u8>, Vec<u8>), Error> {
        let mut template = Vec::new();
        put_u16(&mut template, TPM_ALG_ECC);
        put_u16(&mut template, TPM_ALG_SHA256);
        put_u32(
            &mut template,
            FIXED_TPM | FIXED_PARENT | SENSITIVE_DATA_ORIGIN | USER_WITH_AUTH | NO_DA | SIGN,
        );
        put_tpm2b(&mut template, &[]);
        put_u16(&mut template, TPM_ALG_NULL);
        put_u16(&mut template, TPM_ALG_ECDSA);
        put_u16(&mut template, TPM_ALG_SHA256);
        put_u16(&mut template, TPM_ECC_NIST_P256);
        put_u16(&mut template, TPM_ALG_NULL);
        put_tpm2b(&mut template, &[]);
        put_tpm2b(&mut template, &[]);

        let mut command = Command::with_password_session(TPM_CC_CREATE, parent);
        command.creation_parameters(&template);

        let response = self.execute(command)?;
        let mut reader = Reader(&response);
        reader.u32()?; // parameterSize
        let private = reader.tpm2b()?.to_vec();
        let public = reader.tpm2b()?.to_vec();

        Ok((private, public))
    }

    /// `TPM2_Load` of a key created under `parent`.
    fn load(&mut self, parent: u32, private: &[u8], public: &[u8]) -> Result<u32, Error> {
        let mut command = Command::with_password_session(TPM_CC_LOAD, parent);
        put_tpm2b(&mut command.bytes, private);
        put_tpm2b(&mut command.bytes, public);

        let response = self.execute(command)?;

        Reader(&response).u32()
    }

    /// `TPM2_Sign` of a SHA-256 digest, returning the raw `r || s`.
    fn sign(&mut self, key: u32, digest: &[u8]) -> Result<Vec<u8>, Error> {
        let mut command = Command::with_password_session(TPM_CC_SIGN, key);
        put_tpm2b(&mut command.bytes, digest);
        put_u16(&mut command.bytes, TPM_ALG_ECDSA);
        put_u16(&mut command.bytes, TPM_ALG_SHA256);
        // A null ticket: only restricted keys need proof that the TPM computed the digest.
        put_u16(&mut command.bytes, TPM_ST_HASHCHECK);
        put_u32(&mut command.bytes, TPM_RH_NULL);
        put_tpm2b(&mut command.bytes, &[]);

        let response = self.execute(command)?;
        let mut reader = Reader(&response);
        reader.u32()?; // parameterSize
        if reader.u16()? != TPM_ALG_ECDSA {
            return Err(Error::Malformed("The TPM signed with another scheme"));
        }
        reader.u16()?; // hash
        let r = reader.tpm2b()?;
        let s = reader.tpm2b()?;

        let mut signature = left_pad(r)?;
        signature.extend(left_pad(s)?);

        Ok(signature)
    }

    fn flush(&mut self, handle: u32) -> Result<(), Error> {
        let mut command = Command::new(TPM_ST_NO_SESSIONS, TPM_CC_FLUSH_CONTEXT);
        put_u32(&mut command.bytes, handle);

        self.execute(command)?;

        Ok(())
    }

    /// Sends a command and returns the response after its header.
    fn execute(&mut self, command: Command) -> Result<Vec<u8>, Error> {
        let code = command.code;
        let bytes = command.finish();

        self.0.write_all(&bytes).map_err(Error::Io)?;

        let mut response = vec![0; MAX_RESPONSE];
        let read = self.0.read(&mut response).map_err(Error::Io)?;
        response.truncate(read);

        let mut reader = Reader(&response);
        reader.u16()?; // tag
        let size = reader.u32()? as usize;
        let rc = reader.u32()?;

        if rc != 0 {
            return Err(Error::Response {
                command: code,
                code: rc,
            });
        }
        if size != response.len() {
            return Err(Error::Malformed("The TPM response has the wrong size"));
        }

        Ok(response.split_off(10))
    }
}

/// A command being marshalled: tag, size (filled in by [`Command::finish`]) and command code.
struct Command {
    code: u32,
    bytes: Vec<u8>,
}

impl Command {
    fn new(tag: u16, code: u32) -> Self {
        let mut bytes = Vec::new();
        put_u16(&mut bytes, tag);
        put_u32(&mut bytes, 0);
        put_u32(&mut bytes, code);

        Self { code, bytes }
    }

    /// A command on one handle that is authorized with its empty password.
    fn with_password_session(code: u32, handle: u32) -> Self {
        let mut command = Self::new(TPM_ST_SESSIONS, code);
        put_u32(&mut command.bytes, handle);
        put_u32(&mut command.bytes, 9); // authorizationSize
        put_u32(&mut command.bytes, TPM_RS_PW);
        put_tpm2b(&mut command.bytes, &[]); // nonce
        command.bytes.push(0); // sessionAttributes
        put_tpm2b(&mut command.bytes, &[]); // password

        command
    }

    /// The parameters `TPM2_CreatePrimary` and `TPM2_Create` share: no password or data, the template, no outside info and no PCRs.
    fn creation_parameters(&mut self, template: &[u8]) {
        put_tpm2b(&mut self.bytes, &[0, 0, 0, 0]);
        put_tpm2b(&mut self.bytes, template);
        put_tpm2b(&mut self.bytes, &[]);
        put_u32(&mut self.bytes, 0);
    }

    fn finish(mut self) -> Vec<u8> {
        let size = (self.bytes.len() as u32).to_be_bytes();
        self.bytes[2..6].copy_from_slice(&size);

        self.bytes
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        if self.0.len() < n {
            return Err(Error::Malformed("The TPM response is too short"));
        }
        let (head, tail) = self.0.split_at(n);
        self.0 = tail;

        Ok(head)
    }

    fn u16(&mut self) -> Result<u16, Error> {
        let bytes = self.take(2)?;

        Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
    }

    fn u32(&mut self) -> Result<u32, Error> {
        let bytes = self.take(4)?;

        Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn tpm2b(&mut self) -> Result<&'a [u8], Error> {
        let size = self.u16()? as usize;

        self.take(size)
    }
}

fn put_u16(bytes: &mut Vec<u8>, value: u16) {
    bytes.extend(value.to_be_bytes());
}

fn put_u32(bytes: &mut Vec<u8>, value: u32) {
    bytes.extend(value.to_be_bytes());
}

fn put_tpm2b(bytes: &mut Vec<u8>, value: &[u8]) {
    put_u16(bytes, value.len() as u16);
    bytes.extend(value);
}

/// Reads the public point out of a `TPMT_PUBLIC` of a P-256 key, as `04 || x || y`.
fn ecc_point(public: &[u8]) -> Result<Vec<u8>, Error> {
    let mut reader = Reader(public);

    if reader.u16()? != TPM_ALG_ECC {
        return Err(Error::Malformed("The device key is not an ECC key"));
    }
    reader.u16()?; // nameAlg
    reader.u32()?; // objectAttributes
    reader.tpm2b()?; // authPolicy
    if reader.u16()? != TPM_ALG_NULL {
        reader.take(4)?; // keyBits and mode
    }
    if reader.u16()? != TPM_ALG_NULL {
        reader.u16()?; // hashAlg
    }
    if reader.u16()? != TPM_ECC_NIST_P256 {
        return Err(Error::Malformed("The device key is not a P-256 key"));
    }
    if reader.u16()? != TPM_ALG_NULL {
        reader.u16()?; // hashAlg
    }
    let x = left_pad(reader.tpm2b()?)?;
    let y = left_pad(reader.tpm2b()?)?;

    let mut point = vec![0x04];
    point.extend(x);
    point.extend(y);

    Ok(point)
}

/// Pads a P-256 coordinate or signature half to 32 bytes; the TPM may drop leading zeros.
fn left_pad(value: &[u8]) -> Result<Vec<u8>, Error> {
    if value.len() > 32 {
        return Err(Error::Malformed("A P-256 value is longer than 32 bytes"));
    }

    let mut padded = vec![0; 32 - value.len()];
    padded.extend(value);

    Ok(padded)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_point_of_a_p256_public_area() {
        let mut public = Vec::new();
        put_u16(&mut public, TPM_ALG_ECC);
        put_u16(&mut public, TPM_ALG_SHA256);
        put_u32(&mut public, SIGN);
        put_tpm2b(&mut public, &[]);
        put_u16(&mut public, TPM_ALG_NULL);
        put_u16(&mut public, TPM_ALG_ECDSA);
        put_u16(&mut public, TPM_ALG_SHA256);
        put_u16(&mut public, TPM_ECC_NIST_P256);
        put_u16(&mut public, TPM_ALG_NULL);
        put_tpm2b(&mut public, &[1; 31]);
        put_tpm2b(&mut public, &[2; 32]);

        let point = ecc_point(&public).unwrap();

        assert_eq!(point.len(), 65);
        assert_eq!(point[0..2], [0x04, 0x00]);
        assert_eq!(point[2..33], [1; 31]);
        assert_eq!(point[33..], [2; 32]);
    }

    #[test]
    fn only_errors_are_refusals() {
        let refusal = |code| {
            Error::Response {
                command: TPM_CC_LOAD,
                code,
            }
            .is_refusal()
        };

        assert!(refusal(0x1DF)); // TPM_RC_INTEGRITY for the first parameter
        assert!(!refusal(0x922)); // TPM_RC_RETRY
        assert!(!Error::Io(io::ErrorKind::Interrupted.into()).is_refusal());
    }

    #[test]
    fn a_password_session_command_carries_its_size() {
        let command = Command::with_password_session(TPM_CC_LOAD, 0x8000_0000).finish();

        assert_eq!(command.len(), 10 + 4 + 4 + 9);
        assert_eq!(command[2..6], (command.len() as u32).to_be_bytes());
    }
}
