use anyhow::{Context, Result};
use std::env;
use winreg::RegKey;
use winreg::enums::*;

pub async fn set_autostart(enabled: bool) -> Result<()> {
    // Get path to the current executable
    let exec_path = env::current_exe().context("Failed to get current executable path")?;
    let exec_path_str = format!("\"{}\"", exec_path.to_string_lossy());

    // Open the registry key for autostart configuration
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let run_key = hkcu
        .open_subkey_with_flags(
            r"Software\Microsoft\Windows\CurrentVersion\Run",
            KEY_READ | KEY_WRITE,
        )
        .context("Failed to open registry key for autostart")?;

    if enabled {
        // Add the application to autostart
        run_key
            .set_value("Firezone", &exec_path_str)
            .context("Failed to add application to autostart registry")?;

        tracing::debug!("Added application to autostart: {}", exec_path_str);
    } else {
        // Remove the application from autostart
        match run_key.delete_value("Firezone") {
            Ok(_) => tracing::debug!("Removed application from autostart"),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                return Err(e).context("Failed to remove application from autostart registry");
            }
        }
    }

    Ok(())
}

/// The AppUserModelID Windows attributes our notifications to
///
/// Windows silently drops a toast whose AUMID doesn't match the calling
/// process's identity. Packaged builds run under the sparse MSIX identity, so
/// we register under the package AUMID (`Firezone` is the
/// `<Application Id="Firezone">` from `win_files/AppxManifest.xml`; together
/// with the package family name it forms the AUMID) and the title and icon
/// come from the manifest's `VisualElements`. Un-packaged dev builds (no
/// package identity) fall back to [`crate::BUNDLE_ID`].
/// <https://github.com/tauri-apps/winrt-notification/issues/17#issuecomment-1988715694>
pub(crate) fn notification_app_id() -> String {
    if crate::package_identity::has_package_identity() {
        format!("{}!Firezone", crate::PACKAGE_FAMILY_NAME)
    } else {
        crate::BUNDLE_ID.to_owned()
    }
}

/// Prefix of the directories in `%TEMP%` that hold copies of `firezone-update-progress.exe`.
const UPDATE_PROGRESS_DIR_PREFIX: &str = "firezone-update-";

/// Copies `firezone-update-progress.exe` into a new directory in `%TEMP%`, out of the installer's way.
pub(crate) fn copy_for_update_progress() -> Result<std::path::PathBuf> {
    let exe = std::env::current_exe()
        .context("Failed to get the current executable")?
        .with_file_name("firezone-update-progress.exe");
    let dir = std::env::temp_dir().join(format!(
        "{UPDATE_PROGRESS_DIR_PREFIX}{}",
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir(&dir).with_context(|| format!("Failed to create `{}`", dir.display()))?;
    let copy = dir.join("firezone-update-progress.exe");
    std::fs::copy(&exe, &copy)
        .with_context(|| format!("Failed to copy `{}` to `{}`", exe.display(), copy.display()))?;

    Ok(copy)
}

/// Starts `copy` to show the progress of installing `version`, after which it starts us again.
pub(crate) fn show_update_progress(
    copy: &std::path::Path,
    version: &semver::Version,
) -> Result<()> {
    let exe = std::env::current_exe().context("Failed to get the current executable")?;
    std::process::Command::new(copy)
        .arg(version.to_string())
        .arg(exe)
        .spawn()
        .with_context(|| format!("Failed to start `{}`", copy.display()))?;

    Ok(())
}

pub(crate) fn delete_update_progress_copies() {
    let Ok(entries) = std::fs::read_dir(std::env::temp_dir()) else {
        return;
    };

    for entry in entries.flatten() {
        if !entry
            .file_name()
            .to_string_lossy()
            .starts_with(UPDATE_PROGRESS_DIR_PREFIX)
        {
            continue;
        }

        if let Err(e) = std::fs::remove_dir_all(entry.path()) {
            tracing::debug!(path = %entry.path().display(), "Failed to delete update progress copy: {e}");
        }
    }
}
