use crate::BUNDLE_ID;
use anyhow::{Context as _, Result};
use known_folders::{KnownFolder, get_known_folder_path};
use std::path::PathBuf;

/// Returns e.g. `C:/Users/User/AppData/Local/dev.firezone.client
///
/// This is where we can save config, logs, crash dumps, etc.
/// It's per-user and doesn't roam across different PCs in the same domain.
/// It's read-write for non-elevated processes.
pub fn app_local_data_dir() -> Result<PathBuf> {
    let path = get_known_folder_path(KnownFolder::LocalAppData)
        .context("Can't find %LOCALAPPDATA% dir")?
        .join(crate::BUNDLE_ID);
    Ok(path)
}

/// Path for Tunnel service config that the Tunnel service can write
///
/// All writes should use `atomicfs`.
///
/// On Windows, `C:/ProgramData/$BUNDLE_ID/config`
pub fn tunnel_service_config() -> Option<PathBuf> {
    Some(
        get_known_folder_path(KnownFolder::ProgramData)?
            .join(BUNDLE_ID)
            .join("config"),
    )
}

pub fn tunnel_service_logs() -> Option<PathBuf> {
    Some(
        get_known_folder_path(KnownFolder::ProgramData)?
            .join(BUNDLE_ID)
            .join("data")
            .join("logs"),
    )
}

/// Spool directory for flow logs the Tunnel service writes and uploads.
///
/// A sibling of [`tunnel_service_config`] under `ProgramData`, kept out of the log
/// directory so an exported log bundle never sweeps it up.
pub fn flow_logs() -> Option<PathBuf> {
    Some(
        get_known_folder_path(KnownFolder::ProgramData)?
            .join(BUNDLE_ID)
            .join("flow_logs"),
    )
}

/// Updates the Tunnel service downloads, `C:/ProgramData/$BUNDLE_ID/updates`.
pub fn tunnel_service_updates() -> Option<PathBuf> {
    Some(
        get_known_folder_path(KnownFolder::ProgramData)?
            .join(BUNDLE_ID)
            .join("updates"),
    )
}

/// e.g. `C:\Users\Alice\AppData\Local\dev.firezone.client\data\logs`
///
/// See connlib docs for details
pub fn logs() -> Option<PathBuf> {
    Some(app_local_data_dir().ok()?.join("data").join("logs"))
}

/// System-wide runtime directory.
///
/// On Windows, this is the same as [`user_runtime`] because Windows
/// uses named pipes for IPC rather than filesystem paths.
pub fn root_runtime() -> Option<PathBuf> {
    user_runtime()
}

/// e.g. `C:\Users\Alice\AppData\Local\dev.firezone.client\data`
///
/// Crash handler socket and other temp files go here
pub fn user_runtime() -> Option<PathBuf> {
    Some(app_local_data_dir().ok()?.join("data"))
}

/// e.g. `C:\Users\Alice\AppData\Local\dev.firezone.client\data`
///
/// Things like actor name go here
pub fn session() -> Option<PathBuf> {
    Some(app_local_data_dir().ok()?.join("data"))
}

/// e.g. `C:\Users\Alice\AppData\Local\dev.firezone.client\config`
///
/// See connlib docs for details
pub fn settings() -> Option<PathBuf> {
    Some(app_local_data_dir().ok()?.join("config"))
}

/// Returns the default path for storing the authentication token
///
/// e.g. `C:\ProgramData\dev.firezone.client\token.txt`
pub fn default_token_path() -> PathBuf {
    get_known_folder_path(KnownFolder::ProgramData)
        .expect("ProgramData folder not found. Is %PROGRAMDATA% set?")
        .join(BUNDLE_ID)
        .join("token.txt")
}
