//! Settings owned by the Tunnel service: MDM policies and the protected advanced settings.

use anyhow::{Context as _, Result};
use serde::{Deserialize, Serialize};
use std::{
    net::IpAddr,
    path::{Path, PathBuf},
};
use url::Url;

#[cfg(target_os = "linux")]
#[path = "settings/linux.rs"]
pub(crate) mod mdm;

#[cfg(target_os = "windows")]
#[path = "settings/windows.rs"]
pub(crate) mod mdm;

#[cfg(target_os = "macos")]
#[path = "settings/macos.rs"]
pub(crate) mod mdm;

pub use mdm::load_mdm_settings;

/// Defines all configuration options settable via MDM policies.
///
/// Configuring Firezone via MDM is optional, therefore all of these are [`Option`]s.
/// Some of the policies can simply be enabled but don't have a value themselves.
/// Those are modelled as [`Option<()>`].
///
/// Read exclusively by the privileged Tunnel service and delivered to the GUI
/// over IPC in the `Hello` message, so this needs to be (de)serializable.
#[derive(Clone, Default, Debug, Deserialize, Serialize)]
#[serde(default)]
pub struct MdmSettings {
    pub auth_url: Option<Url>,
    pub api_url: Option<Url>,
    pub log_filter: Option<String>,
    pub account_slug: Option<String>,
    pub hide_admin_portal_menu_item: Option<bool>,
    pub connect_on_start: Option<bool>,
    pub start_on_login: Option<bool>,
    pub check_for_updates: Option<bool>,
    pub support_url: Option<Url>,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct AdvancedSettings {
    // Installs from before the "General" settings split wrote `auth_base_url` to disk.
    #[serde(alias = "auth_base_url")]
    pub auth_url: Url,
    pub api_url: Url,
    pub log_filter: String,
    /// Set only through the CLI's `host-candidates`, so the settings page neither shows nor sends it.
    #[serde(default)]
    pub additional_host_candidates: Vec<IpAddr>,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Serialize)]
pub struct AdvancedSettingsPatch {
    pub auth_url: Option<Url>,
    pub api_url: Option<Url>,
    pub log_filter: Option<String>,
}

impl AdvancedSettingsPatch {
    pub fn apply(self, mut settings: AdvancedSettings) -> AdvancedSettings {
        if let Some(auth_url) = self.auth_url {
            settings.auth_url = auth_url;
        }
        if let Some(api_url) = self.api_url {
            settings.api_url = api_url;
        }
        if let Some(log_filter) = self.log_filter {
            settings.log_filter = log_filter;
        }
        settings
    }

    pub fn is_empty(&self) -> bool {
        self.auth_url.is_none() && self.api_url.is_none() && self.log_filter.is_none()
    }
}

#[cfg(debug_assertions)]
mod defaults {
    pub(crate) const AUTH_URL: &str = "https://app.firez.one";
    pub(crate) const API_URL: &str = "wss://api.firez.one/";
    pub(crate) const LOG_FILTER: &str = "debug";
}

#[cfg(not(debug_assertions))]
mod defaults {
    pub(crate) const AUTH_URL: &str = "https://app.firezone.dev";
    pub(crate) const API_URL: &str = "wss://api.firezone.dev/";
    pub(crate) const LOG_FILTER: &str = "info";
}

impl Default for AdvancedSettings {
    fn default() -> Self {
        Self {
            auth_url: Url::parse(defaults::AUTH_URL).expect("static URL is a valid URL"),
            api_url: Url::parse(defaults::API_URL).expect("static URL is a valid URL"),
            log_filter: defaults::LOG_FILTER.to_string(),
            additional_host_candidates: Vec::default(),
        }
    }
}

pub fn advanced_settings_path() -> Result<PathBuf> {
    Ok(known_dirs::tunnel_service_config()
        .context("`known_dirs::tunnel_service_config` failed")?
        .join("advanced_settings.json"))
}

/// Saves the advanced settings to disk
///
/// Owned exclusively by the privileged Tunnel service. The file lives in
/// `tunnel_service_config()` with restrictive permissions so that other
/// processes running as the same desktop user cannot rewrite values like
/// `auth_url` to redirect the next sign-in to an attacker-controlled backend.
pub async fn save_advanced(settings: &AdvancedSettings) -> Result<()> {
    let path = advanced_settings_path()?;
    let dir = path
        .parent()
        .context("settings path should have a parent")?;

    tokio::fs::create_dir_all(dir).await?;
    set_dir_permissions(dir)?;
    let content = serde_json::to_string(settings)?;
    let write_path = path.clone();
    tokio::task::spawn_blocking(move || atomicfs::write(write_path, content)).await??;
    set_file_permissions(&path)?;

    tracing::debug!(?path, "Saved settings");

    Ok(())
}

/// Return advanced settings if they're stored on disk
///
/// Uses std::fs, so stick it in `spawn_blocking` for async contexts
pub fn load_advanced_settings() -> Result<AdvancedSettings> {
    let path = advanced_settings_path()?;
    let text = std::fs::read_to_string(path)?;
    let settings = serde_json::from_str(&text)?;
    Ok(settings)
}

#[cfg(target_os = "linux")]
fn set_dir_permissions(dir: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    // Owner rwx, `firezone-client` group rx, others none. The group also
    // owns the device-id file in the same directory, which the GUI reads
    // directly; group write would let any group member replace files
    // under the dir, defeating the protected-storage goal.
    let perms = std::fs::Permissions::from_mode(0o750);
    std::fs::set_permissions(dir, perms)?;
    Ok(())
}

/// Protected DACL for the Tunnel service config directory, mirroring
/// `bin_shared::device_id`: Full Access to LocalSystem and
/// `BUILTIN\Administrators`, with Object + Container inheritance so the
/// ACEs propagate to child files (notably the device-id file) and
/// subdirectories.
#[cfg(target_os = "windows")]
fn set_dir_permissions(dir: &Path) -> Result<()> {
    use windows_security::pipe_dacl::{FileRights, PipeDacl, Trustee};
    PipeDacl::new()
        .allow_inheriting(FileRights::FullAccess, Trustee::local_system())
        .allow_inheriting(FileRights::FullAccess, Trustee::builtin_administrators())
        .build()?
        .apply_to_path(dir)
}

#[cfg(not(any(target_os = "linux", target_os = "windows")))]
#[expect(clippy::unnecessary_wraps)]
fn set_dir_permissions(_: &Path) -> Result<()> {
    Ok(())
}

#[cfg(target_os = "linux")]
fn set_file_permissions(path: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    // Owner rw, group nothing, others nothing. Stricter than `firezone-id.json`
    // (`0o640`) because the GUI never reads this file -- it receives the values
    // over IPC.
    let perms = std::fs::Permissions::from_mode(0o600);
    std::fs::set_permissions(path, perms)?;
    Ok(())
}

#[cfg(target_os = "windows")]
fn set_file_permissions(path: &Path) -> Result<()> {
    windows_security::SecurityDescriptor::from_sddl(FILE_SDDL)?.apply_to_path(path)
}

/// SDDL for the on-disk `advanced_settings.json` file.
///
/// `D:P(A;;FA;;;SY)(A;;FA;;;BA)` -- protected DACL, Full Access to
/// LocalSystem and BUILTIN\Administrators only.
#[cfg(target_os = "windows")]
const FILE_SDDL: &str = "D:P(A;;FA;;;SY)(A;;FA;;;BA)";

#[cfg(not(any(target_os = "linux", target_os = "windows")))]
#[expect(clippy::unnecessary_wraps)]
fn set_file_permissions(_: &Path) -> Result<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn independent_patches_preserve_other_saved_settings() {
        let candidates = vec![IpAddr::from([192, 168, 2, 1])];
        let mut saved = AdvancedSettings {
            additional_host_candidates: candidates.clone(),
            ..Default::default()
        };
        for patch in [
            AdvancedSettingsPatch {
                auth_url: Some(Url::parse("https://auth.example.com").unwrap()),
                ..Default::default()
            },
            AdvancedSettingsPatch {
                api_url: Some(Url::parse("wss://api.example.com").unwrap()),
                ..Default::default()
            },
            AdvancedSettingsPatch {
                log_filter: Some("trace".to_owned()),
                ..Default::default()
            },
        ] {
            saved = patch.apply(saved);
        }
        assert_eq!(saved.auth_url.as_str(), "https://auth.example.com/");
        assert_eq!(saved.api_url.as_str(), "wss://api.example.com/");
        assert_eq!(saved.log_filter, "trace");
        assert_eq!(saved.additional_host_candidates, candidates);
    }
}
