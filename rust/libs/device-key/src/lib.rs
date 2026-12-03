//! The P-256 key a device proves its identity with.
//!
//! The portal's device CA issues certificates only for P-256 keys, so every key is an ECDSA
//! P-256 key that signs with SHA-256. Each platform keeps the key in its own key store and
//! implements [`DeviceKey`] for it.

use std::fmt;

/// An ECDSA P-256 key that signs with SHA-256.
pub trait DeviceKey: fmt::Debug + Send + Sync {
    fn public_key(&self) -> PublicKey;

    /// Signs the SHA-256 digest of `message` and returns the DER-encoded ECDSA signature.
    ///
    /// # Errors
    ///
    /// Returns an error if the key store cannot sign.
    fn sign(&self, message: &[u8]) -> Result<Vec<u8>, SignError>;
}

/// A P-256 public key as an uncompressed SEC1 point (`04 || x || y`).
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct PublicKey([u8; 65]);

impl PublicKey {
    pub fn as_bytes(&self) -> &[u8; 65] {
        &self.0
    }
}

impl TryFrom<&[u8]> for PublicKey {
    type Error = InvalidPublicKey;

    fn try_from(point: &[u8]) -> Result<Self, Self::Error> {
        let point = <[u8; 65]>::try_from(point).map_err(|_| InvalidPublicKey)?;
        if point[0] != 0x04 {
            return Err(InvalidPublicKey);
        }

        Ok(Self(point))
    }
}

impl fmt::Debug for PublicKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for byte in &self.0 {
            write!(f, "{byte:02x}")?;
        }

        Ok(())
    }
}

#[derive(Debug, thiserror::Error)]
#[error("Not an uncompressed P-256 point")]
pub struct InvalidPublicKey;

#[derive(Debug, thiserror::Error)]
pub enum SignError {
    /// The key store failed this time but may sign on the next attempt, for example once it has
    /// loaded the key into a TPM that was reset.
    #[error("The key store failed to sign: {0}")]
    Transient(String),
    /// The key store can no longer sign with this key.
    #[error("The key store cannot sign with the key: {0}")]
    Permanent(String),
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_an_uncompressed_point() {
        let point = [[0x04].as_slice(), &[1; 64]].concat();

        let key = PublicKey::try_from(point.as_slice()).expect("an uncompressed point");

        assert_eq!(key.as_bytes().as_slice(), point);
    }

    #[test]
    fn refuses_a_compressed_point() {
        let point = [[0x02].as_slice(), &[1; 32]].concat();

        assert!(PublicKey::try_from(point.as_slice()).is_err());
    }

    #[test]
    fn refuses_an_unprefixed_point() {
        assert!(PublicKey::try_from([1; 65].as_slice()).is_err());
    }
}
