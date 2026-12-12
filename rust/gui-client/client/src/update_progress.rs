//! A window that shows the progress of an update the Tunnel service installs.
//!
//! It runs from a temporary copy of `Firezone.exe` because the installer replaces the original.
//! It starts the installed `Firezone.exe` once the installer is done.

use anyhow::{Context as _, Result};
use semver::Version;
use std::{
    ffi::c_void,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};
use windows::{
    Win32::{
        Foundation::{HWND, LPARAM, S_OK, WPARAM},
        Storage::FileSystem::{
            GetFileVersionInfoSizeW, GetFileVersionInfoW, VS_FIXEDFILEINFO, VerQueryValueW,
        },
        UI::{
            Controls::{
                PBST_ERROR, TASKDIALOG_ELEMENTS, TASKDIALOG_MESSAGES, TASKDIALOG_NOTIFICATIONS,
                TASKDIALOGCONFIG, TDCBF_OK_BUTTON, TDE_CONTENT, TDE_MAIN_INSTRUCTION,
                TDF_CALLBACK_TIMER, TDF_SHOW_MARQUEE_PROGRESS_BAR, TDM_CLICK_BUTTON,
                TDM_ENABLE_BUTTON, TDM_SET_ELEMENT_TEXT, TDM_SET_PROGRESS_BAR_MARQUEE,
                TDM_SET_PROGRESS_BAR_STATE, TDN_CREATED, TDN_TIMER, TaskDialogIndirect,
            },
            WindowsAndMessaging::{IDOK, SendMessageW},
        },
    },
    core::{HRESULT, HSTRING, PCWSTR, w},
};
use windows_service::{
    service::{ServiceAccess, ServiceState},
    service_manager::{ServiceManager, ServiceManagerAccess},
};

/// Prefix of the directories in `%TEMP%` that hold the copies.
const COPY_DIR_PREFIX: &str = "firezone-update-";
const TUNNEL_SERVICE_NAME: &str = "FirezoneClientTunnelService";
/// How long the installer may take before we report a failure.
const TIMEOUT: Duration = Duration::from_secs(5 * 60);

/// Copies the running executable into a new directory in `%TEMP%`.
pub fn copy_current_exe() -> Result<PathBuf> {
    let exe = std::env::current_exe().context("Failed to get the current executable")?;
    let dir = std::env::temp_dir().join(format!("{COPY_DIR_PREFIX}{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&dir).with_context(|| format!("Failed to create `{}`", dir.display()))?;
    let copy = dir.join(exe.file_name().context("Executable has no file name")?);
    std::fs::copy(&exe, &copy)
        .with_context(|| format!("Failed to copy `{}` to `{}`", exe.display(), copy.display()))?;

    Ok(copy)
}

/// Starts `copy` to show the progress of installing `version` over the running executable.
pub fn spawn(copy: &Path, version: &Version) -> Result<()> {
    let exe = std::env::current_exe().context("Failed to get the current executable")?;
    std::process::Command::new(copy)
        .arg("update-progress")
        .arg(version.to_string())
        .arg(exe)
        .spawn()
        .with_context(|| format!("Failed to start `{}`", copy.display()))?;

    Ok(())
}

/// Deletes the copies of earlier updates.
pub fn delete_leftover_copies() {
    let Ok(entries) = std::fs::read_dir(std::env::temp_dir()) else {
        return;
    };

    for entry in entries.flatten() {
        if !entry
            .file_name()
            .to_string_lossy()
            .starts_with(COPY_DIR_PREFIX)
        {
            continue;
        }

        if let Err(e) = std::fs::remove_dir_all(entry.path()) {
            tracing::debug!(path = %entry.path().display(), "Failed to delete update copy: {e}");
        }
    }
}

/// Shows the progress of installing `version` until the installer is done, then starts `exe`.
pub fn run(version: Version, exe: PathBuf) -> Result<()> {
    let mut progress = Progress {
        target: version,
        exe,
        stage: Stage::Preparing,
        started: Instant::now(),
    };

    if let Err(e) = show_dialog(&mut progress) {
        tracing::warn!("Failed to show update progress: {e:#}");

        while !progress.stage.is_done() {
            std::thread::sleep(Duration::from_secs(1));
            progress.poll();
        }
    }

    std::process::Command::new(&progress.exe)
        .spawn()
        .with_context(|| format!("Failed to start `{}`", progress.exe.display()))?;

    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Stage {
    /// The installer has not stopped the Tunnel service yet.
    Preparing,
    Installing,
    Succeeded,
    Failed,
}

#[derive(Debug)]
enum Observation {
    ServiceStopped,
    ServiceRunning {
        /// Version of the installed executable, if we could read it.
        installed: Option<Version>,
    },
}

impl Stage {
    fn observe(self, observation: Observation, target: &Version) -> Self {
        match (self, observation) {
            (Stage::Succeeded, _) => Stage::Succeeded,
            (Stage::Failed, _) => Stage::Failed,
            (_, Observation::ServiceRunning { installed: Some(v) }) if v == *target => {
                Stage::Succeeded
            }
            (Stage::Preparing, Observation::ServiceStopped) => Stage::Installing,
            (Stage::Installing, Observation::ServiceRunning { installed: Some(_) }) => {
                Stage::Failed
            }
            (stage, _) => stage,
        }
    }

    fn is_done(self) -> bool {
        match self {
            Stage::Preparing | Stage::Installing => false,
            Stage::Succeeded | Stage::Failed => true,
        }
    }
}

struct Progress {
    target: Version,
    exe: PathBuf,
    stage: Stage,
    started: Instant,
}

impl Progress {
    /// Advances the stage and returns it if it changed.
    fn poll(&mut self) -> Option<Stage> {
        let stage = if self.started.elapsed() > TIMEOUT && !self.stage.is_done() {
            Stage::Failed
        } else {
            self.stage.observe(observe(&self.exe), &self.target)
        };

        if stage == self.stage {
            return None;
        }

        tracing::debug!(?stage, "Update progressed");
        self.stage = stage;

        Some(stage)
    }
}

fn observe(exe: &Path) -> Observation {
    let state = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .and_then(|manager| manager.open_service(TUNNEL_SERVICE_NAME, ServiceAccess::QUERY_STATUS))
        .and_then(|service| service.query_status());

    match state {
        Ok(status) if status.current_state == ServiceState::Running => {
            Observation::ServiceRunning {
                installed: file_version(exe)
                    .inspect_err(|e| tracing::debug!("Failed to read installed version: {e:#}"))
                    .ok(),
            }
        }
        Ok(_) => Observation::ServiceStopped,
        // The installer removes and re-creates the service.
        Err(e) => {
            tracing::trace!("Failed to query the Tunnel service: {e}");
            Observation::ServiceStopped
        }
    }
}

/// Reads the version from the `VERSIONINFO` resource of `exe`.
fn file_version(exe: &Path) -> Result<Version> {
    let path = HSTRING::from(exe.as_os_str());

    // SAFETY: `path` is a null-terminated string that outlives the call.
    let len = unsafe { GetFileVersionInfoSizeW(&path, None) };
    anyhow::ensure!(len != 0, "`{}` has no version info", exe.display());

    let mut data = vec![0u8; len as usize];
    // SAFETY: `data` has room for the `len` bytes we pass.
    unsafe { GetFileVersionInfoW(&path, None, len, data.as_mut_ptr().cast()) }
        .context("`GetFileVersionInfoW` failed")?;

    let mut info = std::ptr::null_mut::<c_void>();
    let mut info_len = 0u32;
    // SAFETY: `data` holds the version info read above; `info` ends up pointing into it.
    let found = unsafe { VerQueryValueW(data.as_ptr().cast(), w!("\\"), &mut info, &mut info_len) };
    anyhow::ensure!(
        found.as_bool() && !info.is_null() && info_len as usize >= size_of::<VS_FIXEDFILEINFO>(),
        "`{}` has no fixed version info",
        exe.display()
    );
    // SAFETY: `info` points to a `VS_FIXEDFILEINFO` inside `data`, which is not necessarily aligned.
    let info = unsafe { info.cast::<VS_FIXEDFILEINFO>().read_unaligned() };

    Ok(Version::new(
        u64::from(info.dwFileVersionMS >> 16),
        u64::from(info.dwFileVersionMS & 0xffff),
        u64::from(info.dwFileVersionLS >> 16),
    ))
}

fn show_dialog(progress: &mut Progress) -> Result<()> {
    let title = HSTRING::from("Firezone");
    let instruction = HSTRING::from(format!("Updating Firezone to {}", progress.target));
    let content = HSTRING::from("Waiting for the installer...");

    let config = TASKDIALOGCONFIG {
        cbSize: size_of::<TASKDIALOGCONFIG>() as u32,
        dwFlags: TDF_SHOW_MARQUEE_PROGRESS_BAR | TDF_CALLBACK_TIMER,
        dwCommonButtons: TDCBF_OK_BUTTON,
        pszWindowTitle: PCWSTR(title.as_ptr()),
        pszMainInstruction: PCWSTR(instruction.as_ptr()),
        pszContent: PCWSTR(content.as_ptr()),
        pfCallback: Some(dialog_callback),
        lpCallbackData: (&raw mut *progress) as isize,
        ..Default::default()
    };

    // SAFETY: The strings `config` points to and `progress` outlive the dialog.
    unsafe { TaskDialogIndirect(&config, None, None, None) }
        .context("`TaskDialogIndirect` failed")?;

    Ok(())
}

unsafe extern "system" fn dialog_callback(
    hwnd: HWND,
    msg: TASKDIALOG_NOTIFICATIONS,
    _: WPARAM,
    _: LPARAM,
    data: isize,
) -> HRESULT {
    // SAFETY: `data` is the `Progress` that `show_dialog` borrows mutably while the dialog is shown.
    let progress = unsafe { &mut *(data as *mut Progress) };

    match msg {
        TDN_CREATED => {
            send(hwnd, TDM_ENABLE_BUTTON, IDOK.0 as usize, 0);
            send(hwnd, TDM_SET_PROGRESS_BAR_MARQUEE, 1, 0);
        }
        TDN_TIMER => match progress.poll() {
            None | Some(Stage::Preparing) => {}
            Some(Stage::Installing) => set_text(hwnd, TDE_CONTENT, "Installing..."),
            Some(Stage::Succeeded) => {
                send(hwnd, TDM_ENABLE_BUTTON, IDOK.0 as usize, 1);
                send(hwnd, TDM_CLICK_BUTTON, IDOK.0 as usize, 0);
            }
            Some(Stage::Failed) => {
                set_text(hwnd, TDE_MAIN_INSTRUCTION, "Failed to update Firezone");
                set_text(
                    hwnd,
                    TDE_CONTENT,
                    "The update did not complete. Firezone starts with the version that is installed.",
                );
                send(hwnd, TDM_SET_PROGRESS_BAR_MARQUEE, 0, 0);
                send(hwnd, TDM_SET_PROGRESS_BAR_STATE, PBST_ERROR as usize, 0);
                send(hwnd, TDM_ENABLE_BUTTON, IDOK.0 as usize, 1);
            }
        },
        _ => {}
    }

    S_OK
}

fn set_text(hwnd: HWND, element: TASKDIALOG_ELEMENTS, text: &str) {
    let text = HSTRING::from(text);
    send(
        hwnd,
        TDM_SET_ELEMENT_TEXT,
        element.0 as usize,
        text.as_ptr() as isize,
    );
}

fn send(hwnd: HWND, msg: TASKDIALOG_MESSAGES, wparam: usize, lparam: isize) {
    // SAFETY: `hwnd` is the task dialog and `SendMessageW` returns only once it handled the
    // message, so a pointer in `lparam` only needs to be valid for the call.
    unsafe {
        SendMessageW(
            hwnd,
            msg.0 as u32,
            Some(WPARAM(wparam)),
            Some(LPARAM(lparam)),
        )
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn succeeds_once_the_new_version_runs() {
        let target = Version::new(1, 6, 1);

        let stage = Stage::Preparing
            .observe(running(Some(Version::new(1, 6, 0))), &target)
            .observe(Observation::ServiceStopped, &target)
            .observe(running(None), &target)
            .observe(running(Some(target.clone())), &target);

        assert_eq!(stage, Stage::Succeeded);
    }

    #[test]
    fn fails_if_the_old_version_comes_back() {
        let target = Version::new(1, 6, 1);

        let stage = Stage::Preparing
            .observe(Observation::ServiceStopped, &target)
            .observe(running(Some(Version::new(1, 6, 0))), &target);

        assert_eq!(stage, Stage::Failed);
    }

    fn running(installed: Option<Version>) -> Observation {
        Observation::ServiceRunning { installed }
    }
}
