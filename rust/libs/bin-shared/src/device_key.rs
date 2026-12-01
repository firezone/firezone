//! Loads the key that the Clients and the Gateway prove their device identity with.

use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use anyhow::{Context as _, Result};
use device_identity::DeviceIdentity;
use secrecy::SecretString;
use url::Url;
use x509_credential::ClientCertificate;
pub use x509_credential::DeviceKey;

/// The directory of the Tunnel service and the headless Client: the key, its certificate and the device ID.
pub fn client_dir() -> Result<PathBuf> {
    known_dirs::tunnel_service_config().context("Failed to compute the Tunnel service config dir")
}

/// The directory of the Gateway: the key, its certificate and the device ID.
pub fn gateway_dir() -> PathBuf {
    PathBuf::from("/var/lib/firezone")
}

/// Loads the device key from `dir`, or creates it.
///
/// Returns `None` on platforms where the apps keep the key themselves.
///
/// # Errors
///
/// Returns an error when the key cannot be loaded or saved. Without `FIREZONE_ID` a device must not start without its key.
pub fn load(dir: &Path) -> Result<Option<Arc<dyn DeviceKey>>> {
    std::fs::create_dir_all(dir)
        .with_context(|| format!("Failed to create `{}`", dir.display()))?;
    crate::device_id::set_dir_permissions(dir)
        .with_context(|| format!("Failed to set the permissions of `{}`", dir.display()))?;

    let key = x509_keystore::device_key::load_or_create(dir)
        .context("Failed to load or save the device key")?;

    if let Some(key) = &key {
        tracing::info!(kind = %key.kind(), "Loaded the device key");
    }

    Ok(key)
}

/// What a device presents to the portal.
pub struct Credential {
    /// The certificate presented in the TLS handshake, if any.
    pub certificate: Option<ClientCertificate>,
    /// The Firezone device certificate, which the portal socket renews. `None` for a managed device.
    pub device_certificate: Option<DeviceIdentity>,
}

/// Picks what a device presents: a managed device its MDM certificate, any other its Firezone device certificate.
///
/// One handshake presents one certificate, so a device with both presents the MDM certificate.
/// A device without a key (it has `FIREZONE_ID`) and without an MDM certificate presents none.
pub fn credential(
    mdm_certificate: Option<ClientCertificate>,
    key: Option<Arc<dyn DeviceKey>>,
    dir: &Path,
    api_url: &Url,
    token: SecretString,
    user_agent: String,
) -> Credential {
    if let Some(certificate) = mdm_certificate {
        return Credential {
            certificate: Some(certificate),
            device_certificate: None,
        };
    }

    let device_certificate = key.and_then(|key| identity(key, dir, api_url, token, user_agent));

    Credential {
        certificate: device_certificate
            .as_ref()
            .map(DeviceIdentity::client_certificate),
        device_certificate,
    }
}

/// The device certificate of `key`, which the device gets from the portal and presents when it connects.
///
/// Returns `None` when the device must connect without one, i.e. when `api_url` does not use TLS.
fn identity(
    key: Arc<dyn DeviceKey>,
    dir: &Path,
    api_url: &Url,
    token: SecretString,
    user_agent: String,
) -> Option<DeviceIdentity> {
    DeviceIdentity::new(
        key,
        dir,
        api_url,
        token,
        user_agent,
        Arc::new(crate::platform::tcp_socket_factory),
    )
    .inspect_err(|e| tracing::info!("Connecting without a device certificate: {e:#}"))
    .ok()
}
