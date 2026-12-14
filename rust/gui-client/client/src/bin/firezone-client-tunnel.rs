#![cfg_attr(test, allow(clippy::unwrap_used))]

#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

use anyhow::{Result, anyhow};
use bin_shared::{DnsControlMethod, TOKEN_ENV_KEY};
use clap::Parser as _;
use firezone_gui_client::service;
use std::path::PathBuf;

fn main() -> Result<()> {
    rustls::crypto::aws_lc_rs::default_provider()
        .install_default()
        .map_err(|_| anyhow!("Failed to install default crypto provider"))?;

    // Docs indicate that `remove_var` should actually be marked unsafe
    // SAFETY: We haven't spawned any other threads, this code should be the first
    // thing to run after entering `main` and parsing CLI args.
    // So nobody else is reading the environment.
    unsafe {
        // This removes the token from the environment per <https://security.stackexchange.com/a/271285>. We run as root so it may not do anything besides defense-in-depth.
        std::env::remove_var(TOKEN_ENV_KEY);
    }
    assert!(std::env::var(TOKEN_ENV_KEY).is_err());

    let cli = Cli::parse();

    match cli.command {
        Cmd::Install => service::install(),
        Cmd::Run { debug_update_check } => {
            service::run(cli.log_dir, cli.dns_control, debug_update_check)
        }
        #[cfg(debug_assertions)]
        Cmd::RunInteractive {
            skip_peer_verification,
            debug_update_check,
        } => service::run_interactive(cli.dns_control, skip_peer_verification, debug_update_check),
        #[cfg(not(debug_assertions))]
        Cmd::RunInteractive { debug_update_check } => {
            service::run_interactive(cli.dns_control, false, debug_update_check)
        }
        Cmd::RunSmokeTest => service::run_smoke_test(),
    }
}

#[derive(clap::Parser)]
#[command(author, version, about, long_about = None)]
pub struct Cli {
    #[command(subcommand)]
    command: Cmd,

    #[cfg(target_os = "linux")]
    #[arg(long, env = "FIREZONE_DNS_CONTROL", default_value = "systemd-resolved")]
    dns_control: DnsControlMethod,

    #[cfg(target_os = "windows")]
    #[arg(long, env = "FIREZONE_DNS_CONTROL", default_value = "nrpt")]
    dns_control: DnsControlMethod,

    #[cfg(target_os = "macos")]
    #[arg(long, env = "FIREZONE_DNS_CONTROL", default_value = "none")]
    dns_control: DnsControlMethod,

    /// File logging directory. Should be a path that's writeable by the current user.
    #[arg(short, long, env = "LOG_DIR")]
    log_dir: Option<PathBuf>,

    #[command(flatten)]
    partition: bin_shared::max_partition_time::MaxPartitionTimeArgs,
}

#[derive(clap::Subcommand)]
enum Cmd {
    /// Needed to test the Tunnel service on aarch64 Windows,
    /// where the Tauri MSI bundler doesn't work yet
    Install,
    Run {
        /// Pretend to be version 1.0.0 and check for updates right away and every 30 seconds.
        #[arg(long)]
        debug_update_check: bool,
    },
    /// Run the Tunnel service in an interactive terminal instead of as a
    /// background service. Used for local development and debugging.
    RunInteractive {
        /// Skip verifying the identity of the connecting GUI (its installed
        /// path on Linux, the pipe owner on Windows), so the interactive tunnel
        /// service can be paired with a non-installed GUI build. Only exists in
        /// debug builds, so release binaries can't disable the check.
        #[cfg(debug_assertions)]
        #[arg(long)]
        skip_peer_verification: bool,
        /// Pretend to be version 1.0.0 and check for updates right away and every 30 seconds.
        #[arg(long)]
        debug_update_check: bool,
    },
    RunSmokeTest,
}

#[cfg(test)]
mod tests {
    use super::{Cli, Cmd};
    use clap::Parser;
    use std::path::PathBuf;

    const EXE_NAME: &str = "firezone-client-tunnel";

    // Can't remember how Clap works sometimes
    // Also these are examples
    #[test]
    fn cli() {
        let actual =
            Cli::try_parse_from([EXE_NAME, "--log-dir", "bogus_log_dir", "run-interactive"])
                .unwrap();
        assert!(matches!(actual.command, Cmd::RunInteractive { .. }));
        assert_eq!(actual.log_dir, Some(PathBuf::from("bogus_log_dir")));

        let actual = Cli::try_parse_from([EXE_NAME, "run"]).unwrap();
        assert!(matches!(actual.command, Cmd::Run { .. }));
    }
}
