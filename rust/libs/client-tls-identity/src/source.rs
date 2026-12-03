use std::task::{Context, Poll};

use jiff::Timestamp;

use crate::ClientTlsIdentity;

/// Issues a client identity to this device and replaces it over time.
pub trait IdentitySource: Send {
    /// Drives issuance and renewal.
    ///
    /// Returns `Poll::Ready(Ok(()))` whenever [`IdentitySource::identity`] changed.
    ///
    /// # Errors
    ///
    /// Returns an [`IssueError`] if the source cannot get a certificate and retrying cannot help.
    fn poll(&mut self, cx: &mut Context<'_>) -> Poll<Result<(), IssueError>>;

    /// Returns the current identity and when its certificate expires.
    fn identity(&self) -> Option<(ClientTlsIdentity, Timestamp)>;

    /// Discards the current certificate because the portal refused it.
    fn reject(&mut self);
}

/// An [`IdentitySource`] cannot get a certificate, for a reason that retrying cannot fix.
#[derive(Debug, thiserror::Error)]
pub enum IssueError {
    #[error("The portal refused the token")]
    InvalidToken,
    /// The portal refused the request, in its own words.
    #[error("{0}")]
    Rejected(String),
}
