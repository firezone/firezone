//! Lets the debug Tunnel service download the latest release and install it over whatever is installed
//! when it starts again.

use anyhow::{Context as _, Result, bail};
use std::time::{Duration, Instant};
use subprocess::Exec;

const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(3 * 60);
const MSIEXEC_TIMEOUT: Duration = Duration::from_secs(30);
const INSTALL_TIMEOUT: Duration = Duration::from_secs(10 * 60);

pub(crate) fn run() -> Result<()> {
    tracing::info!(
        "=== update test: the Tunnel service downloads the latest release and installs it on restart ==="
    );

    let download_log = std::env::temp_dir().join("firezone-installs-update-download.log");
    let tunnel = start_tunnel_service(&download_log)?;
    let downloaded = wait_for_log(&download_log, "Downloaded update", DOWNLOAD_TIMEOUT);
    tunnel.kill().context("Failed to kill tunnel service")?;
    let _ = tunnel.wait();
    downloaded?;

    let tunnel_log = std::env::temp_dir().join("firezone-installs-update-install.log");
    let tunnel = start_tunnel_service(&tunnel_log)?;
    let msiexec_started = wait_for_msiexec(&tunnel_log);
    tunnel.kill().context("Failed to kill tunnel service")?;
    let _ = tunnel.wait();
    msiexec_started?;

    let offered = offered_version(&std::fs::read_to_string(&tunnel_log)?)
        .with_context(|| format!("No `Starting msiexec` line in `{}`", tunnel_log.display()))?;
    tracing::info!(%offered, "Tunnel service started installing an update");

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

/// Waits until `msiexec` writes its log or exits, or fails to start.
fn wait_for_msiexec(tunnel_log: &std::path::Path) -> Result<()> {
    let log_dir = std::path::PathBuf::from(std::env::var("ProgramData")?)
        .join(r"dev.firezone.client\data\logs");

    let started = Instant::now();
    loop {
        let log = std::fs::read_to_string(tunnel_log)?;
        if let Some(error) = log
            .lines()
            .find(|line| line.contains("Failed to install update"))
        {
            bail!("Tunnel service failed to start `msiexec`: {error}");
        }
        if let Some(exited) = log.lines().find(|line| line.contains("`msiexec` exited")) {
            if !exited.contains("exit code: 0") || exited.contains("exit code: 0x") {
                bail!("`msiexec` failed: {exited}");
            }

            return Ok(());
        }
        if wrote_msiexec_log(&log_dir) {
            return Ok(());
        }
        if started.elapsed() > MSIEXEC_TIMEOUT {
            bail!("`msiexec` neither wrote its log nor exited within {MSIEXEC_TIMEOUT:?}");
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn wrote_msiexec_log(log_dir: &std::path::Path) -> bool {
    std::fs::read_dir(log_dir).is_ok_and(|entries| {
        entries.flatten().any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with("msiexec.") && name.ends_with(".log"))
        })
    })
}

fn start_tunnel_service(log: &std::path::Path) -> Result<subprocess::Job> {
    let tunnel = crate::tunnel_service_command()
        .args([
            "--debug-update-check",
            "run-interactive",
            "--skip-peer-verification",
        ])
        .stdout(std::fs::File::create(log)?)
        .start()?;

    Ok(tunnel)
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

/// The version of the MSI in the Tunnel service's log line about starting `msiexec`.
fn offered_version(log: &str) -> Option<String> {
    let line = log
        .lines()
        .find(|line| line.contains("Starting `msiexec`"))?;
    let (_, msi) = line.split_once("Firezone_")?;
    let (version, _) = msi.split_once(".msi")?;

    Some(version.to_owned())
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
