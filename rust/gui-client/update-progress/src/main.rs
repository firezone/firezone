//! Shows the progress of an update that the Tunnel service installs, then starts `Firezone.exe`.
//!
//! The GUI runs a copy of this from `%TEMP%` because the installer replaces the original.

#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

#[cfg(target_os = "windows")]
mod imp;

#[cfg(target_os = "windows")]
fn main() -> anyhow::Result<()> {
    use anyhow::Context as _;

    let exe = std::env::args_os()
        .nth(1)
        .context("Usage: firezone-update-progress <Firezone.exe>")?;

    imp::run(exe.into())
}

#[cfg(not(target_os = "windows"))]
fn main() {}
