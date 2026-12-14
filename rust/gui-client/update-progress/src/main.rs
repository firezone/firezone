//! Shows the progress of an update that the Tunnel service installs, then starts `Firezone.exe`.
//!
//! The GUI runs a copy of this from `%TEMP%` because the installer replaces the original.

#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

#[cfg(target_os = "windows")]
mod imp;

#[cfg(target_os = "windows")]
#[derive(clap::Parser)]
struct Cli {
    /// The `Firezone.exe` to start once the installer is done.
    exe: std::path::PathBuf,
    /// The version being installed, if known.
    version: Option<semver::Version>,
}

#[cfg(target_os = "windows")]
fn main() -> anyhow::Result<()> {
    use clap::Parser as _;

    let cli = Cli::parse();

    imp::run(cli.exe, cli.version)
}

#[cfg(not(target_os = "windows"))]
fn main() {}
