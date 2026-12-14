use std::{path::PathBuf, time::Duration};

use anyhow::{Result, bail};
use bin_shared::{DnsControlMethod, signals};

use client_ipc::SocketId;

/// Cross-platform entry point for systemd / Windows services
///
/// Linux uses the CLI args from here, Windows does not
pub fn run(
    log_dir: Option<PathBuf>,
    dns_control: DnsControlMethod,
    debug_update_check: bool,
) -> Result<()> {
    let (_handle, log_filter_reloader, _flow_log_guard, _cleanup) =
        crate::logging::setup_tunnel(log_dir)?;
    if !elevation_check()? {
        bail!("Tunnel service failed its elevation check, try running as admin / root");
    }
    let rt = async_runtime::current_thread()?;
    let _guard = rt.enter();
    let mut signals = signals::Terminate::new()?;

    rt.block_on(super::ipc_listen(
        dns_control,
        &log_filter_reloader,
        SocketId::Tunnel,
        &mut signals,
        debug_update_check,
    ))
    .inspect_err(|e| tracing::error!("IPC service failed: {e:#}"))?;

    rt.shutdown_timeout(Duration::from_secs(1)); // Ensure we don't block forever on a task in the blocking pool.

    Ok(())
}

/// Returns true if the Tunnel service can run properly
// Fallible on Windows
#[expect(clippy::unnecessary_wraps)]
pub fn elevation_check() -> Result<bool> {
    Ok(nix::unistd::getuid().is_root())
}

pub fn install() -> Result<()> {
    bail!("`install_ipc_service` not implemented and not needed on Linux")
}

/// Does nothing, the Tunnel service only installs updates on Windows.
#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn delete_stale_downloads(_: &semver::Version) -> Result<Option<semver::Version>> {
    Ok(None)
}

/// Does nothing, the GUI links to the download instead.
#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn download_update(_: &crate::updates::Release) -> Result<()> {
    Ok(())
}

#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn delete_downloads() -> Result<()> {
    Ok(())
}

pub(crate) fn is_boot_install_due() -> bool {
    false
}

pub(crate) enum StagedUpdate {}

impl StagedUpdate {
    pub(crate) fn install(self) -> Result<()> {
        match self {}
    }
}

#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn stage_update(_: crate::updates::Release) -> Result<StagedUpdate> {
    bail!("Installing updates is not supported on Linux")
}
