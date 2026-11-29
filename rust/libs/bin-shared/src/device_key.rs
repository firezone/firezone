//! Loads the key that the Clients and the Gateway prove their device identity with.

use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use anyhow::{Context as _, Result};
use device_identity::DeviceIdentity;
use secrecy::SecretString;
use url::Url;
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

/// The device certificate of `key`, which the device gets from the portal and presents when it connects.
///
/// Returns `None` when the device must connect without one, i.e. when `api_url` does not use TLS.
pub fn identity(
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
