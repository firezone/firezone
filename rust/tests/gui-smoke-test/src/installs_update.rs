//! Lets the debug Tunnel service download the latest release and install it over whatever is installed.

use crate::{App, ExitStatusExt as _};
use anyhow::{Context as _, Result, bail};
use std::time::{Duration, Instant};
use subprocess::Exec;

const INSTALL_UPDATE_URL: &str = "firezone-fd0020211111://install_update";
const OFFER_TIMEOUT: Duration = Duration::from_secs(3 * 60);
const MSIEXEC_TIMEOUT: Duration = Duration::from_secs(30);
const INSTALL_TIMEOUT: Duration = Duration::from_secs(10 * 60);

pub(crate) fn run(app: &App) -> Result<()> {
    tracing::info!(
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
    let gui = app
        .gui_command(&[])
        .stdout(std::fs::File::create(&gui_log)?)
        .start()?;

    // Clicking the notification before the update is downloaded does nothing,
    // so click until the GUI quits for the installer.
    let started = Instant::now();
    let gui_exit = loop {
        if let Some(status) = gui.wait_timeout(Duration::from_secs(10))? {
            break status;
        }
        if started.elapsed() > OFFER_TIMEOUT {
            bail!("The GUI did not start installing an update within {OFFER_TIMEOUT:?}");
        }
        let _ = app
            .gui_command(&["open-deep-link", INSTALL_UPDATE_URL])
            .join();
    };

    gui_exit.fz_exit_ok().context("GUI process")?;

    // The Tunnel service starts `msiexec` once the GUI is gone. The installer
    // then starts the real Tunnel service, which needs the pipe.
    let started = Instant::now();
    while !std::fs::read_to_string(&tunnel_log)?.contains("Starting `msiexec`") {
        if started.elapsed() > MSIEXEC_TIMEOUT {
            bail!("Tunnel service did not start `msiexec` within {MSIEXEC_TIMEOUT:?}");
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    tunnel.kill().context("Failed to kill tunnel service")?;
    let _ = tunnel.wait();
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
