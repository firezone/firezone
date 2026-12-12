//! This file is a stub only to do Tauri UI dev natively on a Mac.
use anyhow::Result;

pub async fn set_autostart(_enabled: bool) -> Result<()> {
    tracing::warn!("set_autostart is not implemented on macOS; skipping");

    Ok(())
}

pub(crate) fn notification_app_id() -> String {
    crate::BUNDLE_ID.to_owned()
}

/// Checks for updates in the GUI.
///
/// The checker always runs; the controller enforces the `checkForUpdates`
/// MDM policy once it receives the authoritative settings over IPC.
pub(crate) fn spawn_update_checker(
    updates_tx: tokio::sync::mpsc::Sender<Option<crate::updates::Release>>,
    _: tokio::sync::mpsc::Sender<crate::controller::ControllerRequest>,
    debug_mode: bool,
) {
    tokio::spawn(async move {
        let Err(error) = crate::updates::checker_task(updates_tx, debug_mode).await;
        tracing::error!("Error in updates::checker_task: {error:#}");
    });
}

pub(crate) fn copy_for_update_progress() -> anyhow::Result<std::path::PathBuf> {
    anyhow::bail!("Installing updates is only supported on Windows")
}

pub(crate) fn show_update_progress(_: &std::path::Path, _: &semver::Version) -> anyhow::Result<()> {
    anyhow::bail!("Installing updates is only supported on Windows")
}

pub(crate) fn delete_update_progress_copies() {}
