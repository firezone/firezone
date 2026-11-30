//! Logging setup for the Tunnel service and clearing its log files

pub use ::logging::*;

use anyhow::{Context as _, Result};
use std::{
    io::ErrorKind::NotFound,
    path::{Path, PathBuf},
};
use tracing_subscriber::{EnvFilter, Layer, Registry, layer::SubscriberExt};

/// Starts logging for the production Tunnel service
///
/// Returns: A `Handle` that must be kept alive. Dropping it stops logging
/// and flushes the log file.
pub fn setup_tunnel(
    log_path: Option<PathBuf>,
) -> Result<(
    logging::file::Handle,
    logging::FilterReloadHandle,
    Option<flow_log_writer::Guard>,
    logging::CleanupHandle,
)> {
    // If `log_dir` is Some, use that. Else call `tunnel_service_logs`
    let log_path = log_path.map_or_else(
        || {
            known_dirs::tunnel_service_logs()
                .context("Should be able to compute Tunnel service logs dir")
        },
        Ok,
    )?;
    std::fs::create_dir_all(&log_path)
        .context("We should have permissions to create our log dir")?;

    let directives = get_log_filter();

    let (file_filter, file_reloader) = logging::try_filter(&directives)?;
    let (stdout_filter, stdout_reloader) = logging::try_filter(&directives)?;

    let (file_layer, file_handle) = logging::file::layer(&log_path, "tunnel-service");

    let stdout_layer = tracing_subscriber::fmt::layer()
        .with_ansi(logging::stdout_supports_ansi())
        .event_format(logging::Format::new().without_timestamp());

    let (flow_log_layer, flow_log_guard) =
        known_dirs::flow_logs().map(flow_log_writer::layer).unzip();

    let subscriber = Registry::default()
        .with(file_layer.with_filter(file_filter))
        .with(stdout_layer.with_filter(stdout_filter))
        .with(flow_log_layer)
        .with(logging::sentry_layer());
    logging::init(subscriber)?;

    tracing::info!(
        arch = std::env::consts::ARCH,
        os = std::env::consts::OS,
        version = env!("CARGO_PKG_VERSION"),
        ?directives,
        system_uptime = bin_shared::uptime::get().map(tracing::field::debug),
        log_path = %log_path.display(),
        "`tunnel service` started logging"
    );

    let cleanup = logging::start_log_cleanup_thread(
        vec![log_path],
        logging::DEFAULT_MAX_SIZE_MB,
        logging::DEFAULT_CLEANUP_INTERVAL,
    )?;

    Ok((
        file_handle,
        file_reloader.merge(stdout_reloader),
        flow_log_guard,
        cleanup,
    ))
}

/// Sets up logging for stdout only, with INFO level by default
pub fn setup_stdout() -> Result<FilterReloadHandle> {
    let directives = get_log_filter();
    let (filter, reloader) = logging::try_filter(&directives)?;
    let layer = tracing_subscriber::fmt::layer()
        .event_format(logging::Format::new())
        .with_filter(filter);
    let subscriber = Registry::default().with(layer);
    logging::init(subscriber)?;

    Ok(reloader)
}
/// Reads the log filter for the Tunnel service or for debug commands
///
/// e.g. `info`
///
/// Reads from:
/// 1. `RUST_LOG` env var
/// 2. `settings::load_advanced_settings()` (the protected on-disk settings file)
/// 3. Hard-coded default `DEFAULT_LOG_FILTER`
fn get_log_filter() -> String {
    #[cfg(not(debug_assertions))]
    const DEFAULT_LOG_FILTER: &str = "info";
    #[cfg(debug_assertions)]
    const DEFAULT_LOG_FILTER: &str = "debug";

    if let Ok(filter) = std::env::var(EnvFilter::DEFAULT_ENV) {
        return filter;
    }

    if let Ok(settings) = crate::settings::load_advanced_settings()
        && EnvFilter::try_new(&settings.log_filter).is_ok()
    {
        return settings.log_filter;
    }

    DEFAULT_LOG_FILTER.to_string()
}

pub async fn clear_service_logs() -> Result<()> {
    clear_logs(&known_dirs::tunnel_service_logs().context("Can't compute service logs dir")?).await
}

/// Deletes all `.log` files in `path`.
pub async fn clear_logs(path: &Path) -> Result<()> {
    let mut dir = match tokio::fs::read_dir(path).await {
        Ok(x) => x,
        Err(error) => {
            if matches!(error.kind(), NotFound) {
                // In smoke tests, the Tunnel service runs in debug mode, so it won't write any logs to disk. If the Tunnel service's log dir doesn't exist, we shouldn't crash, it's correct to simply not delete the non-existent files
                return Ok(());
            }
            // But any other error like permissions errors, should bubble.
            return Err(error.into());
        }
    };

    let mut result = Ok(());

    // If we can't delete some files due to permission errors, just keep going
    // and delete as much as we can, then return the most recent error
    while let Some(entry) = dir
        .next_entry()
        .await
        .context("Failed to read next dir entry")?
    {
        if entry
            .file_name()
            .to_str()
            .is_none_or(|name| !name.ends_with("log") && name != "latest")
        {
            continue;
        }

        if let Err(e) = tokio::fs::remove_file(entry.path()).await {
            result = Err(e);
        }
    }

    result.context("Failed to delete at least one file")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn only_deletes_log_files() {
        let dir = tempfile::tempdir().unwrap();

        std::fs::write(dir.path().join("first.log"), "log file 1").unwrap();
        std::fs::write(dir.path().join("second.log"), "log file 1").unwrap();
        std::fs::write(dir.path().join("not_a_logfile.tmp"), "something important").unwrap();

        clear_logs(dir.path()).await.unwrap();

        assert_eq!(
            std::fs::read_to_string(dir.path().join("not_a_logfile.tmp")).unwrap(),
            "something important"
        );
    }
}
