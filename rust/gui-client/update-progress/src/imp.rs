use anyhow::{Context as _, Result};
use std::{
    path::PathBuf,
    time::{Duration, Instant},
};
use windows::{
    Win32::{
        Foundation::{HWND, LPARAM, S_OK, WPARAM},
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
    core::{HRESULT, HSTRING, PCWSTR},
};
use windows_service::{
    service::{ServiceAccess, ServiceState},
    service_manager::{ServiceManager, ServiceManagerAccess},
};

const TUNNEL_SERVICE_NAME: &str = "FirezoneClientTunnelService";
/// How long the installer may take before we report a failure.
const TIMEOUT: Duration = Duration::from_secs(5 * 60);

/// Shows the progress of an update until the Tunnel service runs again, then starts `exe`.
pub fn run(exe: PathBuf) -> Result<()> {
    let mut progress = Progress {
        stage: Stage::Preparing,
        started: Instant::now(),
    };

    if show_dialog(&mut progress).is_err() {
        while !progress.stage.is_done() {
            std::thread::sleep(Duration::from_secs(1));
            progress.poll();
        }
    }

    std::process::Command::new(&exe)
        .spawn()
        .with_context(|| format!("Failed to start `{}`", exe.display()))?;

    Ok(())
}

struct Progress {
    stage: Stage,
    started: Instant,
}

impl Progress {
    /// Advances the stage and returns it if it changed.
    fn poll(&mut self) -> Option<Stage> {
        let stage = if self.started.elapsed() > TIMEOUT && !self.stage.is_done() {
            Stage::Failed
        } else {
            self.stage.observe(is_service_running())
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

impl Stage {
    fn observe(self, service_running: bool) -> Self {
        match (self, service_running) {
            (Stage::Preparing, false) => Stage::Installing,
            (Stage::Installing, true) => Stage::Succeeded,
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

/// The installer removes and re-creates the service, so a missing service counts as stopped.
fn is_service_running() -> bool {
    ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)
        .and_then(|manager| manager.open_service(TUNNEL_SERVICE_NAME, ServiceAccess::QUERY_STATUS))
        .and_then(|service| service.query_status())
        .is_ok_and(|status| status.current_state == ServiceState::Running)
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
    let instruction = HSTRING::from("Updating Firezone");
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
    fn succeeds_once_the_service_runs_again() {
        let stage = Stage::Preparing
            .observe(true)
            .observe(false)
            .observe(false)
            .observe(true);

        assert_eq!(stage, Stage::Succeeded);
    }
}
