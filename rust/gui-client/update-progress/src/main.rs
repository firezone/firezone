//! Shows the progress of an update that the Tunnel service installs, then starts `Firezone.exe`.
//!
//! The GUI runs a copy of this from `%TEMP%` because the installer replaces the original.

#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

#[cfg(target_os = "windows")]
mod imp;

#[cfg(target_os = "windows")]
#[derive(clap::Parser)]
struct Cli {
    /// The version being installed.
    version: semver::Version,
    /// The `Firezone.exe` to start once the installer is done.
    exe: std::path::PathBuf,
}

#[cfg(target_os = "windows")]
fn main() -> anyhow::Result<()> {
    use clap::Parser as _;

    let cli = Cli::parse();

    imp::run(cli.version, cli.exe)
}

#[cfg(not(target_os = "windows"))]
fn main() {}
