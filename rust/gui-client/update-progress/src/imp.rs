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

const TUNNEL_SERVICE_NAME: &str = "FirezoneClientTunnelService";
/// How long the installer may take before we report a failure.
const TIMEOUT: Duration = Duration::from_secs(5 * 60);

/// Shows the progress of installing `version` until the installer is done, then starts `exe`.
///
/// Without a `version`, the installer is done once the Tunnel service runs again.
pub fn run(exe: PathBuf, version: Option<Version>) -> Result<()> {
    let mut progress = Progress {
        target: version,
        exe,
        stage: Stage::Preparing,
        started: Instant::now(),
    };

    if show_dialog(&mut progress).is_err() {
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

struct Progress {
    target: Option<Version>,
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
            self.stage.observe(observe(&self.exe), self.target.as_ref())
        };

        if stage == self.stage {
            return None;
        }

        self.stage = stage;

        Some(stage)
    }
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
    fn observe(self, observation: Observation, target: Option<&Version>) -> Self {
        match (self, observation) {
            (Stage::Succeeded, _) => Stage::Succeeded,
            (Stage::Failed, _) => Stage::Failed,
            (_, Observation::ServiceRunning { installed: Some(v) }) if target == Some(&v) => {
                Stage::Succeeded
            }
            (Stage::Preparing, Observation::ServiceStopped) => Stage::Installing,
            (Stage::Installing, Observation::ServiceRunning { installed: Some(_) })
                if target.is_none() =>
            {
                Stage::Succeeded
            }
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

fn observe(exe: &Path) -> Observation {
    let state = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .and_then(|manager| manager.open_service(TUNNEL_SERVICE_NAME, ServiceAccess::QUERY_STATUS))
        .and_then(|service| service.query_status());

    match state {
        Ok(status) if status.current_state == ServiceState::Running => {
            Observation::ServiceRunning {
                installed: file_version(exe).ok(),
            }
        }
        Ok(_) => Observation::ServiceStopped,
        // The installer removes and re-creates the service.
        Err(_) => Observation::ServiceStopped,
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

/// Shows a task dialog with a marquee progress bar until the update is done.
///
/// `TaskDialogIndirect` runs the dialog's message loop and blocks until the dialog closes.
/// `TDF_CALLBACK_TIMER` makes it call [`dialog_callback`] about every 200 ms with `TDN_TIMER`,
/// which polls `progress` and updates the dialog through `TDM_*` messages:
///
/// - On success, it clicks OK itself, which closes the dialog.
/// - On failure, it shows the error and enables OK for the user to close it.
///
/// OK is disabled until then, and without `TDF_ALLOW_DIALOG_CANCELLATION` there is no other way to
/// close the dialog.
fn show_dialog(progress: &mut Progress) -> Result<()> {
    let title = HSTRING::from("Firezone");
    let instruction = HSTRING::from(match &progress.target {
        Some(target) => format!("Updating Firezone to {target}"),
        None => "Updating Firezone".to_owned(),
    });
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
            .observe(running(Some(Version::new(1, 6, 0))), Some(&target))
            .observe(Observation::ServiceStopped, Some(&target))
            .observe(running(None), Some(&target))
            .observe(running(Some(target.clone())), Some(&target));

        assert_eq!(stage, Stage::Succeeded);
    }

    #[test]
    fn fails_if_the_old_version_comes_back() {
        let target = Version::new(1, 6, 1);

        let stage = Stage::Preparing
            .observe(Observation::ServiceStopped, Some(&target))
            .observe(running(Some(Version::new(1, 6, 0))), Some(&target));

        assert_eq!(stage, Stage::Failed);
    }

    #[test]
    fn without_a_target_succeeds_once_the_service_runs_again() {
        let stage = Stage::Preparing
            .observe(running(Some(Version::new(1, 6, 0))), None)
            .observe(Observation::ServiceStopped, None)
            .observe(running(Some(Version::new(1, 6, 0))), None);

        assert_eq!(stage, Stage::Succeeded);
    }

    fn running(installed: Option<Version>) -> Observation {
        Observation::ServiceRunning { installed }
    }
}
