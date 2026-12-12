use anyhow::{Result, bail};
use bin_shared::DnsControlMethod;
use std::path::PathBuf;

pub fn run(log_dir: Option<PathBuf>, _dns_control: DnsControlMethod) -> Result<()> {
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

/// Does nothing, the GUI checks for updates itself.
#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn check_for_updates(
    _: tokio::sync::watch::Sender<Option<crate::updates::Release>>,
    _: tokio::sync::mpsc::Receiver<()>,
) {
}

#[expect(clippy::unused_async, reason = "Signature must match Windows.")]
pub(crate) async fn install_update(_: crate::updates::Release) -> Result<()> {
    bail!("Installing updates is only supported on Windows")
}
