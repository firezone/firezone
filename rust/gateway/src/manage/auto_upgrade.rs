use ::auto_upgrade::{Component, Release};
use anyhow::{Context, Result};
use semver::Version;
use serde::Deserialize;
use std::process::Command;

const SERVICE: &str = "firezone-gateway-upgrade.service";
const GATEWAY_ID_PATH: &str = "/var/lib/firezone/gateway_id";

pub fn run() -> Result<()> {
    let plan = check()?;
    let bucket = plan.bucket.as_ref().map_err(|e| anyhow::anyhow!("{e:#}"))?;
    println!("{}", plan.summary());

    if decide(&plan.installed, &plan.latest, plan.rollout, *bucket) != Decision::Upgrade {
        return Ok(());
    }

    apt_get(&["update"])?;
    apt_get(&[
        "install",
        "-y",
        "--only-upgrade",
        &format!("firezone-gateway={}", plan.latest),
    ])?;

    Ok(())
}

pub fn status(timer: &str, verbose: bool) {
    print!("{}", render(&status_lines(timer, verbose)));
}

fn status_lines(timer: &str, verbose: bool) -> Vec<Line> {
    let mut lines = Vec::new();
    let enabled = command_stdout("systemctl", &["is-enabled", timer]).trim() == "enabled";

    if enabled {
        let schedule = command_stdout(
            "systemctl",
            &["show", timer, "-p", "TimersCalendar", "--value"],
        );
        let listed = command_stdout(
            "systemctl",
            &["list-timers", "--all", "--output=json", timer],
        );

        lines.push(Line::field("Automatic upgrades", "enabled"));
        lines.push(Line::field(
            "Schedule",
            parse_schedule(&schedule).unwrap_or("unknown"),
        ));
        match parse_list_timers(&listed) {
            Ok(times) => {
                lines.push(Line::field("Next check", render_usec(times.next)));
                lines.push(Line::field("Last check", render_usec(times.last)));
            }
            Err(e) => lines.push(Line::field(
                "Next check",
                format!("unknown, `systemctl list-timers --output=json` is not supported ({e})"),
            )),
        }
    } else {
        lines.push(Line::field("Automatic upgrades", "disabled"));
    }
    lines.push(Line::Blank);

    let plan = match check() {
        Ok(plan) => plan,
        Err(e) => {
            lines.push(Line::Text(format!("Failed to check for upgrades: {e:#}")));
            return lines;
        }
    };

    lines.push(Line::field("Installed version", plan.installed.to_string()));
    lines.push(Line::field("Latest version", plan.latest.to_string()));
    lines.push(Line::Text(availability(
        &plan.installed,
        &plan.latest,
        enabled,
    )));

    if verbose {
        lines.push(Line::Blank);
        lines.push(Line::field("Rollout", format!("{}%", plan.rollout)));
        match &plan.bucket {
            Ok(bucket) => lines.push(Line::field("Bucket", bucket.to_string())),
            Err(e) => lines.push(Line::field("Bucket", format!("unknown ({e:#})"))),
        }
        let last_message = command_stdout(
            "journalctl",
            &["-u", SERVICE, "-o", "json", "-n", "1", "--no-pager"],
        );
        if let Some(message) = parse_journal_message(&last_message) {
            lines.push(Line::field("Last output", message));
        }
    }

    lines
}

enum Line {
    Field(&'static str, String),
    Text(String),
    Blank,
}

impl Line {
    fn field(label: &'static str, value: impl Into<String>) -> Self {
        Self::Field(label, value.into())
    }
}

/// Renders `lines`, aligning the values of all fields.
fn render(lines: &[Line]) -> String {
    let width = lines
        .iter()
        .filter_map(|line| match line {
            Line::Field(label, _) => Some(label.len() + 1),
            Line::Text(_) | Line::Blank => None,
        })
        .max()
        .unwrap_or_default();

    lines
        .iter()
        .map(|line| match line {
            Line::Field(label, value) => format!("{:<width$} {value}\n", format!("{label}:")),
            Line::Text(text) => format!("{text}\n"),
            Line::Blank => "\n".to_owned(),
        })
        .collect()
}

fn availability(installed: &Version, latest: &Version, enabled: bool) -> String {
    if latest <= installed {
        return "This Gateway is up to date.".to_owned();
    }
    if enabled {
        return format!("Version {latest} will be installed automatically.");
    }

    format!(
        "Version {latest} is available. Run `sudo firezone-gateway auto-upgrade enable` to install it automatically."
    )
}

fn command_stdout(program: &str, args: &[&str]) -> String {
    Command::new(program)
        .args(args)
        .output()
        .map(|output| String::from_utf8_lossy(&output.stdout).into_owned())
        .unwrap_or_default()
}

#[derive(Debug, PartialEq, Deserialize)]
struct TimerTimes {
    next: Option<u64>,
    last: Option<u64>,
}

fn parse_list_timers(json: &str) -> Result<TimerTimes, serde_json::Error> {
    let timers = serde_json::from_str::<Vec<TimerTimes>>(json)?;

    Ok(timers.into_iter().next().unwrap_or(TimerTimes {
        next: None,
        last: None,
    }))
}

/// Extracts the calendar expression from `TimersCalendar`, e.g. `{ OnCalendar=Sun *-*-* 18:00:00 ; next_elapse=... }`.
fn parse_schedule(timers_calendar: &str) -> Option<&str> {
    let (_, rest) = timers_calendar.split_once("OnCalendar=")?;
    let (schedule, _) = rest.split_once(" ;")?;

    Some(schedule)
}

fn parse_journal_message(json: &str) -> Option<String> {
    #[derive(Deserialize)]
    struct Entry {
        #[serde(rename = "MESSAGE")]
        message: String,
    }

    let Entry { message } = serde_json::from_str(json.lines().next()?).ok()?;

    Some(message)
}

fn render_usec(usec: Option<u64>) -> String {
    usec.filter(|usec| *usec > 0)
        .and_then(|usec| jiff::Timestamp::from_microsecond(i64::try_from(usec).ok()?).ok())
        .map_or_else(|| "none".to_owned(), |timestamp| timestamp.to_string())
}

struct Plan {
    installed: Version,
    latest: Version,
    rollout: u8,
    bucket: Result<u8>,
}

impl Plan {
    fn summary(&self) -> String {
        let Self {
            installed,
            latest,
            rollout,
            bucket,
        } = self;

        let Ok(bucket) = bucket else {
            if latest > installed {
                return format!("Version {latest} is available, but this Gateway's ID is unknown");
            }
            return format!("Installed version {installed} is up to date (latest is {latest})");
        };

        match decide(installed, latest, *rollout, *bucket) {
            Decision::Current => {
                format!("Installed version {installed} is up to date (latest is {latest})")
            }
            Decision::NotRolledOut => format!(
                "Skipping {latest}: rollout is at {rollout}% and this Gateway is in bucket {bucket}"
            ),
            Decision::Upgrade => format!(
                "Upgrading from {installed} to {latest}: rollout is at {rollout}% and this Gateway is in bucket {bucket}"
            ),
        }
    }
}

#[derive(Debug, PartialEq)]
enum Decision {
    Current,
    NotRolledOut,
    Upgrade,
}

fn decide(installed: &Version, latest: &Version, rollout: u8, bucket: u8) -> Decision {
    if latest <= installed {
        return Decision::Current;
    }
    if !::auto_upgrade::includes(rollout, bucket) {
        return Decision::NotRolledOut;
    }

    Decision::Upgrade
}

fn check() -> Result<Plan> {
    let Release { version, rollout } = fetch_latest()?;
    let installed = installed_version()?;
    let bucket = gateway_id().map(|id| ::auto_upgrade::bucket(&id, &version));

    Ok(Plan {
        installed,
        latest: version,
        rollout,
        bucket,
    })
}

fn fetch_latest() -> Result<Release> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();

    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(::auto_upgrade::fetch_latest(
            Component::Gateway,
            &format!("Firezone Gateway/{}", env!("CARGO_PKG_VERSION")),
        ))
}

fn installed_version() -> Result<Version> {
    let output = Command::new("dpkg-query")
        .args(["--showformat=${Version}", "--show", "firezone-gateway"])
        .output()
        .context("Failed to run `dpkg-query`")?;
    anyhow::ensure!(
        output.status.success(),
        "`firezone-gateway` is not installed as a package"
    );
    let version = String::from_utf8_lossy(&output.stdout);

    Version::parse(version.trim())
        .with_context(|| format!("Failed to parse installed version `{version}`"))
}

fn gateway_id() -> Result<String> {
    #[derive(Deserialize)]
    struct GatewayId {
        id: String,
    }

    let content = std::fs::read_to_string(GATEWAY_ID_PATH)
        .with_context(|| format!("Failed to read `{GATEWAY_ID_PATH}`"))?;
    let GatewayId { id } = serde_json::from_str(&content)
        .with_context(|| format!("Failed to parse `{GATEWAY_ID_PATH}`"))?;

    Ok(id)
}

fn apt_get(args: &[&str]) -> Result<()> {
    let status = Command::new("apt-get")
        .args(args)
        .env("DEBIAN_FRONTEND", "noninteractive")
        .status()
        .context("Failed to run `apt-get`")?;
    anyhow::ensure!(
        status.success(),
        "`apt-get {}` exited with {status}",
        args.join(" ")
    );

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decides_upgrade() {
        let installed = Version::new(1, 6, 8);
        let latest = Version::new(1, 6, 9);

        assert_eq!(decide(&installed, &installed, 100, 0), Decision::Current);
        assert_eq!(decide(&latest, &installed, 100, 0), Decision::Current);
        assert_eq!(decide(&installed, &latest, 10, 10), Decision::NotRolledOut);
        assert_eq!(decide(&installed, &latest, 0, 0), Decision::NotRolledOut);
        assert_eq!(decide(&installed, &latest, 10, 9), Decision::Upgrade);
    }

    #[test]
    fn summarises_plan() {
        let plan = Plan {
            installed: Version::new(1, 6, 8),
            latest: Version::new(1, 6, 9),
            rollout: 10,
            bucket: Ok(42),
        };

        assert_eq!(
            plan.summary(),
            "Skipping 1.6.9: rollout is at 10% and this Gateway is in bucket 42"
        );
    }

    #[test]
    fn describes_availability() {
        let old = Version::new(1, 6, 8);
        let new = Version::new(1, 6, 9);

        assert_eq!(
            availability(&new, &new, true),
            "This Gateway is up to date."
        );
        assert_eq!(
            availability(&old, &new, true),
            "Version 1.6.9 will be installed automatically."
        );
        assert!(availability(&old, &new, false).starts_with("Version 1.6.9 is available."));
    }

    #[test]
    fn aligns_fields() {
        let lines = [
            Line::field("Automatic upgrades", "enabled"),
            Line::Blank,
            Line::field("Latest version", "1.6.9"),
            Line::Text("This Gateway is up to date.".to_owned()),
        ];

        assert_eq!(
            render(&lines),
            "Automatic upgrades: enabled\n\nLatest version:     1.6.9\nThis Gateway is up to date.\n"
        );
    }

    #[test]
    fn parses_list_timers() {
        let json = r#"[{"next":1766254351000000,"left":1766254351000000,"last":1766167951000000,"passed":1766167951000000,"unit":"firezone-gateway-upgrade.timer","activates":"firezone-gateway-upgrade.service"}]"#;
        let times = parse_list_timers(json).unwrap();

        assert_eq!(render_usec(times.next), "2025-12-20T18:12:31Z");
        assert_eq!(render_usec(times.last), "2025-12-19T18:12:31Z");
    }

    #[test]
    fn parses_never_run_timer() {
        let json = r#"[{"next":1766254351000000,"left":1766254351000000,"last":null,"passed":null,"unit":"firezone-gateway-upgrade.timer","activates":"firezone-gateway-upgrade.service"}]"#;

        assert_eq!(render_usec(parse_list_timers(json).unwrap().last), "none");
    }

    #[test]
    fn rejects_text_list_timers() {
        assert!(parse_list_timers("NEXT LEFT LAST PASSED UNIT ACTIVATES").is_err());
    }

    #[test]
    fn parses_schedule() {
        assert_eq!(
            parse_schedule(
                "{ OnCalendar=Sun *-*-* 18:00:00 ; next_elapse=Sun 2026-12-20 18:00:00 UTC }\n"
            ),
            Some("Sun *-*-* 18:00:00")
        );
        assert_eq!(parse_schedule(""), None);
    }

    #[test]
    fn parses_journal_message() {
        let json = r#"{"__REALTIME_TIMESTAMP":"1766167951000000","MESSAGE":"Installed version 1.6.9 is up to date (latest is 1.6.9)","_SYSTEMD_UNIT":"firezone-gateway-upgrade.service"}"#;

        assert_eq!(
            parse_journal_message(json).as_deref(),
            Some("Installed version 1.6.9 is up to date (latest is 1.6.9)")
        );
    }
}
