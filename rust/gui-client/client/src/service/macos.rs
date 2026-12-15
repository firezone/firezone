use anyhow::{Result, bail};
use bin_shared::{DnsControlMethod, signals};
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

#[expect(clippy::unused_async, reason = "Matches the Windows signature")]
pub(crate) async fn install_downloaded_update(_: &mut signals::Terminate) -> bool {
    false
}

#[expect(clippy::unused_async, reason = "Matches the Windows signature")]
pub(crate) async fn check_for_updates(
    _: String,
    _: tokio::sync::watch::Sender<Option<semver::Version>>,
) {
}

pub fn enable_debug_update_check() {}
