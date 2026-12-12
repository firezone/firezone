use anyhow::{Context as _, Result};

pub async fn set_autostart(enabled: bool) -> Result<()> {
    let dir = dirs::config_local_dir()
        .context("Can't compute `config_local_dir`")?
        .join("autostart");
    let link = dir.join("firezone-client-gui.desktop");
    if enabled {
        tokio::fs::create_dir_all(&dir)
            .await
            .context("Can't create autostart dir")?;
        let target = std::path::Path::new("/usr/share/applications/firezone-client-gui.desktop");
        // If the link already exists, delete it
        tokio::fs::remove_file(&link).await.ok();
        tokio::fs::symlink(target, link)
            .await
            .context("Can't create autostart link")?;
        tracing::info!("Enabled autostart.");
    } else if tokio::fs::try_exists(&link) // I think this else-if is less intuitive, but Clippy insisted
        .await
        .context("Can't check if autostart link exists")?
    {
        tokio::fs::remove_file(&link)
            .await
            .context("Can't remove autostart link")?;
        tracing::info!("Disabled autostart.");
    } else {
        tracing::info!("Autostart is already disabled.");
    }
    Ok(())
}

/// The application name that desktops use to group our notifications.
pub(crate) fn notification_app_id() -> String {
    "Firezone".to_owned()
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
