use anyhow::{Result, bail};
use bin_shared::DnsControlMethod;
use std::path::PathBuf;

pub fn run(
    log_dir: Option<PathBuf>,
    _dns_control: DnsControlMethod,
    _debug_update_check: bool,
) -> Result<()> {
    // We call this here to avoid a dead-code warning.
    let (_handle, _log_filter_reloader, _flow_log_guard, _cleanup) =
        crate::logging::setup_tunnel(log_dir)?;

    bail!("not implemented")
}

pub fn elevation_check() -> Result<bool> {
    bail!("not implemented")
}

pub fn install() -> Result<()> {
    bail!("not implemented")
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

#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn install_update(_: crate::updates::Release) -> Result<()> {
    bail!("Installing updates is only supported on Windows")
}
