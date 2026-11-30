//! The protocol a newly launched process speaks to the running Firezone GUI.

use secrecy::{ExposeSecret as _, SecretString};
use std::net::IpAddr;

/// IPC messages that a newly launched process (a second instance, a deep-link
/// handler or a CLI subcommand) may send to the running instance of Firezone.
#[derive(Debug, serde::Deserialize, serde::Serialize)]
pub enum ClientMsg {
    Deeplink(url::Url),
    NewInstance,
    OpenTrayMenu,
    CloseTrayMenu,
    ListResources,
    SetInternetResourceEnabled(bool),
    Status,
    SignOut,
    /// Bring the tunnel up, signing in with `token` or else with the stored one.
    Connect {
        #[serde(serialize_with = "serialize_token")]
        token: Option<SecretString>,
    },
    /// End the session, keeping the stored token.
    Disconnect,
    ListAdditionalHostCandidates,
    /// Replace the stored additional host candidates, applying them to a running session.
    SetAdditionalHostCandidates(Vec<IpAddr>),
}

fn serialize_token<S>(token: &Option<SecretString>, serializer: S) -> Result<S::Ok, S::Error>
where
    S: serde::Serializer,
{
    match token {
        Some(token) => serializer.serialize_some(token.expose_secret()),
        None => serializer.serialize_none(),
    }
}

/// IPC messages that the running instance sends back in reply to a [`ClientMsg`].
#[derive(Debug, PartialEq, serde::Deserialize, serde::Serialize)]
pub enum ServerMsg {
    Ack,
    Resources(Vec<connlib_model::ResourceView>),
    Status(TunnelStatus),
    AdditionalHostCandidates(Vec<IpAddr>),
}

/// Why the running instance could not carry out a [`ClientMsg`].
///
/// [`ServerError::NotConnected`] and [`ServerError::NotSignedIn`] are called out
/// on their own because the CLI reports them as a plain fact rather than as a
/// failure with a cause chain.
#[derive(Debug, PartialEq, thiserror::Error, serde::Deserialize, serde::Serialize)]
pub enum ServerError {
    #[error("Not connected.")]
    NotConnected,
    #[error("Not signed in.")]
    NotSignedIn {
        /// Where to sign in through a browser to be shown a token to copy.
        sign_in_url: String,
    },
    #[error("{0}")]
    Other(String),
}

/// The running instance's state, as reported to the CLI.
#[derive(Debug, PartialEq, serde::Deserialize, serde::Serialize)]
pub enum TunnelStatus {
    /// No tunnel is up. Whether a stored token would still work is not knowable
    /// until it is tried, so nothing is said about it.
    Disconnected,
    /// Signing in to the portal, or raising the tunnel once it has answered.
    Connecting,
    /// The portal has named the session. Either can be absent when it did not.
    Connected {
        account_slug: Option<String>,
        actor_name: Option<String>,
    },
}
