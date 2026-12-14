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

/// Starts a copy of `firezone-update-progress.exe` in `%TEMP%`, out of the installer's way,
/// to show the progress of installing `version`, after which it starts us again.
pub(crate) fn show_update_progress(version: Option<&semver::Version>) -> Result<()> {
    let exe = std::env::current_exe().context("Failed to get the current executable")?;
    let bin = exe.with_file_name("firezone-update-progress.exe");
    let dir = std::env::temp_dir().join("firezone-update");
    std::fs::create_dir_all(&dir)
        .with_context(|| format!("Failed to create `{}`", dir.display()))?;
    let copy = dir.join("firezone-update-progress.exe");
    std::fs::copy(&bin, &copy)
        .with_context(|| format!("Failed to copy `{}` to `{}`", bin.display(), copy.display()))?;
    std::process::Command::new(&copy)
        .arg(exe)
        .args(version.map(ToString::to_string))
        .spawn()
        .with_context(|| format!("Failed to start `{}`", copy.display()))?;

    Ok(())
}

/// Whether Windows Installer is installing something, during which it holds the `_MSIExecute` mutex.
pub(crate) fn is_installer_running() -> bool {
    use windows::{
        Win32::{
            Foundation::ERROR_FILE_NOT_FOUND,
            System::Threading::{OpenMutexW, SYNCHRONIZATION_SYNCHRONIZE},
        },
        core::{Owned, w},
    };

    // SAFETY: The name is a static, null-terminated string.
    match unsafe {
        OpenMutexW(
            SYNCHRONIZATION_SYNCHRONIZE,
            false,
            w!("Global\\_MSIExecute"),
        )
    } {
        // SAFETY: We own the handle `OpenMutexW` returned.
        Ok(handle) => {
            drop(unsafe { Owned::new(handle) });
            true
        }
        Err(e) => e.code() != ERROR_FILE_NOT_FOUND.to_hresult(),
    }
}
