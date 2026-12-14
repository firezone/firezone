//! Shows the progress of an update that the Tunnel service installs, then starts `Firezone.exe`.
//!
//! Usage: `firezone-update-progress <version> <path to Firezone.exe>`
//!
//! The GUI runs a copy of this from `%TEMP%` because the installer replaces the original.

#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

#[cfg(target_os = "windows")]
mod imp;

#[cfg(target_os = "windows")]
fn main() -> anyhow::Result<()> {
    use anyhow::Context as _;

    let mut args = std::env::args_os().skip(1);
    let version = args
        .next()
        .context("Missing version")?
        .to_str()
        .context("Version is not UTF-8")?
        .parse()?;
    let exe = args.next().context("Missing path to `Firezone.exe`")?;

    imp::run(version, exe.into())
}

#[cfg(not(target_os = "windows"))]
fn main() {}
