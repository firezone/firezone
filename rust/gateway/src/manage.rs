//! Management commands for a Gateway installed from the `.deb` package.

#![expect(
    clippy::print_stdout,
    reason = "These commands talk to the user directly."
)]

use anyhow::{Context, Result};
use portal_socket::AutoUpgrades;
use secrecy::{ExposeSecret as _, SecretString};

mod auto_upgrade;

const ETC_FIREZONE_GATEWAY_TOKEN: &str = "/etc/firezone/gateway-token";
const UPGRADE_TIMER: &str = "firezone-gateway-upgrade.timer";
/// The symlink that `systemctl enable` creates for [`UPGRADE_TIMER`].
const ENABLED_UPGRADE_TIMER: &str =
    "/etc/systemd/system/timers.target.wants/firezone-gateway-upgrade.timer";
const UPGRADE_SCHEDULE_DROP_IN: &str =
    "/etc/systemd/system/firezone-gateway-upgrade.timer.d/schedule.conf";

#[derive(Debug, clap::Subcommand)]
pub enum Command {
    /// Securely store the Gateway's token on disk.
    Authenticate {
        /// If an existing token is found, replace it.
        #[arg(long, default_value_t = false)]
        replace: bool,
    },
    /// Enable the Gateway's systemd service.
    EnableService,
    /// Disable the Gateway's systemd service.
    DisableService,
    /// Manage automatic upgrades of the Gateway package.
    #[command(subcommand)]
    AutoUpgrade(AutoUpgrade),
}

#[derive(Debug, clap::Subcommand)]
pub enum AutoUpgrade {
    /// Enable automatic upgrades.
    Enable {
        /// When to check for upgrades, as a systemd `OnCalendar` expression, e.g. "daily".
        #[arg(long)]
        schedule: Option<String>,
    },
    /// Disable automatic upgrades, keeping the schedule.
    Disable,
    /// Show whether automatic upgrades are enabled and which version is available.
    Status {
        /// Also show details of the staged rollout and the last check's output.
        #[arg(long)]
        verbose: bool,
    },
    /// Check for a new version now and install it if it has been rolled out to this Gateway.
    Run,
}

pub fn run(command: Command) -> Result<()> {
    anyhow::ensure!(
        cfg!(target_os = "linux"),
        "Only supported on Linux right now"
    );

    match command {
        Command::Authenticate { replace } => {
            ensure_root()?;
            authenticate(replace)?
        }
        Command::EnableService => {
            ensure_root()?;
            systemctl("enable --now firezone-gateway.service")
                .context("Failed to enable `firezone-gateway.service`")?;

            println!("Successfully enabled `firezone-gateway.service`");
        }
        Command::DisableService => {
            ensure_root()?;
            systemctl("disable firezone-gateway.service")
                .context("Failed to disable `firezone-gateway.service`")?;

            println!("Successfully disabled `firezone-gateway.service`");
        }
        Command::AutoUpgrade(AutoUpgrade::Enable { schedule }) => {
            ensure_root()?;
            auto_upgrade_enable(schedule.as_deref())?
        }
        Command::AutoUpgrade(AutoUpgrade::Disable) => {
            ensure_root()?;
            systemctl(&format!("disable --now {UPGRADE_TIMER}"))
                .with_context(|| format!("Failed to disable `{UPGRADE_TIMER}`"))?;

            println!("Successfully disabled automatic upgrades");
        }
        Command::AutoUpgrade(AutoUpgrade::Status { verbose }) => {
            auto_upgrade::status(UPGRADE_TIMER, verbose)
        }
        Command::AutoUpgrade(AutoUpgrade::Run) => {
            ensure_root()?;
            auto_upgrade::run()?
        }
    }

    Ok(())
}

/// Returns whether the upgrade timer is enabled.
///
/// Looks for the symlink because `firezone-gateway.service` forbids Unix sockets, which `systemctl` needs to talk to systemd.
pub fn auto_upgrades() -> AutoUpgrades {
    if std::path::Path::new(ENABLED_UPGRADE_TIMER).is_symlink() {
        AutoUpgrades::Enabled
    } else {
        AutoUpgrades::Disabled
    }
}

fn authenticate(replace: bool) -> Result<()> {
    if let Ok(existing) = std::fs::read_to_string(ETC_FIREZONE_GATEWAY_TOKEN)
        && !existing.trim().is_empty()
        && !replace
    {
        anyhow::bail!(
            "Found existing token at {ETC_FIREZONE_GATEWAY_TOKEN}, use --replace to overwrite"
        );
    }

    let token = loop {
        println!("Paste the token from the portal's deploy page:");

        let token = rpassword::read_password().context("Failed to read token from stdin")?;

        if token.trim().is_empty() {
            continue;
        }

        break SecretString::new(token.into_boxed_str());
    };

    write_token(token.expose_secret())
        .with_context(|| format!("Failed to write to `{ETC_FIREZONE_GATEWAY_TOKEN}`"))?;

    println!("Successfully installed token");
    println!("Tip: You can now start the Gateway with `firezone-gateway enable-service`");

    Ok(())
}

fn auto_upgrade_enable(schedule: Option<&str>) -> Result<()> {
    match schedule {
        Some(schedule) => {
            let output = std::process::Command::new("systemd-analyze")
                .args(["calendar", schedule])
                .output()
                .context("Failed to run `systemd-analyze`")?;
            anyhow::ensure!(
                output.status.success(),
                "Invalid schedule `{schedule}`: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            );

            let path = std::path::Path::new(UPGRADE_SCHEDULE_DROP_IN);
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir)
                    .with_context(|| format!("Failed to create `{}`", dir.display()))?;
            }
            atomicfs::write(path, schedule_drop_in(schedule))
                .with_context(|| format!("Failed to write `{UPGRADE_SCHEDULE_DROP_IN}`"))?;
        }
        None => match std::fs::remove_file(UPGRADE_SCHEDULE_DROP_IN) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => {
                return Err(e).context(format!("Failed to remove `{UPGRADE_SCHEDULE_DROP_IN}`"));
            }
        },
    }

    systemctl("daemon-reload").context("Failed to reload systemd")?;
    systemctl(&format!("enable --now {UPGRADE_TIMER}"))
        .with_context(|| format!("Failed to enable `{UPGRADE_TIMER}`"))?;

    println!("Successfully enabled automatic upgrades");
    print!(
        "{}",
        command_output("systemctl", &["list-timers", UPGRADE_TIMER])?
    );

    Ok(())
}

fn schedule_drop_in(schedule: &str) -> String {
    format!("[Timer]\nOnCalendar=\nOnCalendar={schedule}\n")
}

fn command_output(program: &str, args: &[&str]) -> Result<String> {
    let output = std::process::Command::new(program)
        .args(args)
        .output()
        .with_context(|| format!("Failed to run `{program}`"))?;

    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(target_os = "linux")]
fn write_token(token: &str) -> Result<()> {
    use std::io::Write as _;
    use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};

    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o400)
        .open(ETC_FIREZONE_GATEWAY_TOKEN)?;

    // `mode` only applies when the file is created.
    file.set_permissions(std::fs::Permissions::from_mode(0o400))?;
    file.write_all(token.as_bytes())?;

    Ok(())
}

#[cfg(not(target_os = "linux"))]
fn write_token(token: &str) -> Result<()> {
    std::fs::write(ETC_FIREZONE_GATEWAY_TOKEN, token)?;

    Ok(())
}

fn ensure_root() -> Result<()> {
    anyhow::ensure!(is_root(), "Must be executed as root");

    Ok(())
}

#[cfg(target_os = "linux")]
fn is_root() -> bool {
    nix::unistd::Uid::current().is_root()
}

#[cfg(not(target_os = "linux"))]
fn is_root() -> bool {
    true
}

fn systemctl(args: &str) -> Result<()> {
    let output = std::process::Command::new("systemctl")
        .args(args.split_ascii_whitespace())
        .output()?;

    anyhow::ensure!(
        output.status.success(),
        "`systemctl {args}` exited with {}",
        output.status
    );

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn schedule_drop_in_resets_default() {
        assert_eq!(
            schedule_drop_in("Sun 18:00"),
            "[Timer]\nOnCalendar=\nOnCalendar=Sun 18:00\n"
        );
    }
}
