//! Lets the debug Tunnel service download the latest release and install it over whatever is installed.

use crate::{App, ExitStatusExt as _};
use anyhow::{Context as _, Result, bail};
use std::time::{Duration, Instant};
use subprocess::Exec;

const INSTALL_UPDATE_URL: &str = "firezone-fd0020211111://install_update";
const OFFER_TIMEOUT: Duration = Duration::from_secs(3 * 60);
const MSIEXEC_TIMEOUT: Duration = Duration::from_secs(30);
const INSTALL_TIMEOUT: Duration = Duration::from_secs(10 * 60);

/// With `on_quit`, the GUI installs the update as it quits. Otherwise, it installs it on a click.
pub(crate) fn run(app: &App, on_quit: bool) -> Result<()> {
    tracing::info!(
        on_quit,
        "=== update test: the Tunnel service downloads and installs the latest release ==="
    );

    let tunnel_log = std::env::temp_dir().join("firezone-installs-update-tunnel.log");
    let tunnel = crate::tunnel_service_command()
        .args([
            "run-interactive",
            "--skip-peer-verification",
            "--debug-update-check",
        ])
        .stdout(std::fs::File::create(&tunnel_log)?)
        .start()?;
    let gui_log = std::env::temp_dir().join("firezone-installs-update-gui.log");

    let gui_exit = if on_quit {
        wait_for_log(&tunnel_log, "Downloaded update", OFFER_TIMEOUT)?;
        let gui = app
            .gui_command(&["--quit-after", "10"])
            .stdout(std::fs::File::create(&gui_log)?)
            .start()?;

        gui.wait_timeout(OFFER_TIMEOUT)?
            .with_context(|| format!("The GUI did not quit within {OFFER_TIMEOUT:?}"))?
    } else {
        let gui = app
            .gui_command(&[])
            .stdout(std::fs::File::create(&gui_log)?)
            .start()?;

        // Clicking the notification before the update is downloaded does nothing,
        // so click until the GUI quits for the installer.
        let started = Instant::now();
        loop {
            if let Some(status) = gui.wait_timeout(Duration::from_secs(10))? {
                break status;
            }
            if started.elapsed() > OFFER_TIMEOUT {
                bail!("The GUI did not start installing an update within {OFFER_TIMEOUT:?}");
            }
            let _ = app
                .gui_command(&["open-deep-link", INSTALL_UPDATE_URL])
                .join();
        }
    };

    gui_exit.fz_exit_ok().context("GUI process")?;

    // The Tunnel service starts `msiexec` once the GUI is gone. The installer
    // then starts the real Tunnel service, which needs the pipe.
    wait_for_log(&tunnel_log, "Starting `msiexec`", MSIEXEC_TIMEOUT)?;
    let msiexec_started = wait_for_msiexec(&tunnel_log);
    tunnel.kill().context("Failed to kill tunnel service")?;
    let _ = tunnel.wait();
    msiexec_started?;
    if let Some(error) = std::fs::read_to_string(&tunnel_log)?
        .lines()
        .find(|line| line.contains("Failed to install update"))
    {
        bail!("Tunnel service failed to start `msiexec`: {error}");
    }

    let offered = offered_version(&std::fs::read_to_string(&gui_log)?)
        .with_context(|| format!("No `Installing update` line in `{}`", gui_log.display()))?;
    tracing::info!(%offered, "GUI started installing an update");

    let started = Instant::now();
    while !(installed_version().as_deref() == Some(offered.as_str()) && is_service_running()) {
        if started.elapsed() > INSTALL_TIMEOUT {
            bail!("Firezone {offered} is not installed and running after {INSTALL_TIMEOUT:?}");
        }
        std::thread::sleep(Duration::from_secs(5));
    }

    tracing::info!("=== update test complete: Firezone {offered} is installed ===");

    Ok(())
}

/// Waits until `msiexec` writes its log or exits.
///
/// The installer starts the real Tunnel service, which needs the pipe that the debug Tunnel
/// service holds, so we must not wait for `msiexec` to exit after a successful start.
fn wait_for_msiexec(tunnel_log: &std::path::Path) -> Result<()> {
    let msiexec_log = std::path::PathBuf::from(std::env::var("ProgramData")?)
        .join(r"dev.firezone.client\config\update\msiexec.log");

    let started = Instant::now();
    loop {
        if let Some(exited) = std::fs::read_to_string(tunnel_log)?
            .lines()
            .find(|line| line.contains("`msiexec` exited"))
        {
            if !exited.contains("exit code: 0") || exited.contains("exit code: 0x") {
                bail!("`msiexec` failed: {exited}");
            }

            return Ok(());
        }
        if msiexec_log.exists() {
            return Ok(());
        }
        if started.elapsed() > MSIEXEC_TIMEOUT {
            bail!("`msiexec` neither wrote its log nor exited within {MSIEXEC_TIMEOUT:?}");
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn wait_for_log(log: &std::path::Path, line: &str, timeout: Duration) -> Result<()> {
    let started = Instant::now();
    while !std::fs::read_to_string(log)?.contains(line) {
        if started.elapsed() > timeout {
            bail!("`{}` has no `{line}` after {timeout:?}", log.display());
        }
        std::thread::sleep(Duration::from_millis(100));
    }

    Ok(())
}

/// The version in the GUI's `Installing update version=…` log line.
fn offered_version(log: &str) -> Option<String> {
    log.lines()
        .find(|line| line.contains("Installing update"))?
        .split_whitespace()
        .find_map(|field| field.strip_prefix("version="))
        .map(ToOwned::to_owned)
}

/// The `DisplayVersion` of the installed Firezone, as Programs and Features shows it.
fn installed_version() -> Option<String> {
    let uninstall = winreg::RegKey::predef(winreg::enums::HKEY_LOCAL_MACHINE)
        .open_subkey(r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall")
        .ok()?;

    uninstall
        .enum_keys()
        .filter_map(|name| uninstall.open_subkey(name.ok()?).ok())
        .filter(|key| {
            key.get_value::<String, _>("DisplayName")
                .is_ok_and(|n| n == "Firezone")
        })
        .find_map(|key| key.get_value("DisplayVersion").ok())
}

fn is_service_running() -> bool {
    Exec::cmd("sc.exe")
        .args(["query", "FirezoneClientTunnelService"])
        .capture()
        .is_ok_and(|capture| capture.stdout_str().contains("RUNNING"))
}
