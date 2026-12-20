use anyhow::{Context, Result};
use semver::Version;
use serde::Deserialize;
use std::{process::Command, time::Duration};

const RELEASES_URL: &str = "https://rest-api.firezone.dev/releases";
const SERVICE: &str = "firezone-gateway-upgrade.service";
const GATEWAY_ID_PATH: &str = "/var/lib/firezone/gateway_id";

pub fn run() -> Result<()> {
    let plan = check()?;
    let bucket = plan.bucket.as_ref().map_err(|e| anyhow::anyhow!("{e:#}"))?;
    println!("Rollout: {}%, bucket: {bucket}", plan.rollout);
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
    match check() {
        Ok(plan) => {
            println!("Installed version: {}", plan.installed);
            println!("Latest version:    {}", plan.latest);
            println!("Upgrade:           {}", plan.summary());
            if verbose {
                println!("Rollout:           {}%", plan.rollout);
                match &plan.bucket {
                    Ok(bucket) => println!("Bucket:            {bucket}"),
                    Err(e) => println!("Bucket:            unknown ({e:#})"),
                }
            }
        }
        Err(e) => println!("Failed to check for upgrades: {e:#}"),
    }

    let state = command_stdout("systemctl", &["is-enabled", timer]);
    let schedule = command_stdout(
        "systemctl",
        &["show", timer, "-p", "TimersCalendar", "--value"],
    );
    let listed = command_stdout(
        "systemctl",
        &["list-timers", "--all", "--output=json", timer],
    );
    let last_message = command_stdout(
        "journalctl",
        &["-u", SERVICE, "-o", "json", "-n", "1", "--no-pager"],
    );

    println!();
    println!("Timer:             {}", state.trim());
    println!(
        "Schedule:          {}",
        parse_schedule(&schedule).unwrap_or("none")
    );
    match parse_list_timers(&listed) {
        Ok(times) => {
            println!("Next run:          {}", render_usec(times.next));
            println!("Last run:          {}", render_usec(times.last));
        }
        Err(e) => println!(
            "Next run:          unknown, `systemctl list-timers --output=json` is not supported ({e})"
        ),
    }
    if let Some(message) = parse_journal_message(&last_message) {
        println!("Last output:       {message}");
    }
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
                "Version {latest} is being rolled out gradually and has not reached this Gateway yet"
            ),
            Decision::Upgrade => format!("Upgrading from {installed} to {latest}"),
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
    if !rollout::includes(rollout, bucket) {
        return Decision::NotRolledOut;
    }

    Decision::Upgrade
}

fn check() -> Result<Plan> {
    let releases = fetch_releases()?;
    let installed = installed_version()?;
    let bucket = gateway_id().map(|id| rollout::bucket(&id, &releases.gateway));

    Ok(Plan {
        installed,
        latest: releases.gateway,
        rollout: releases.gateway_rollout,
        bucket,
    })
}

#[derive(Debug, Deserialize)]
struct Releases {
    gateway: Version,
    #[serde(default, deserialize_with = "u8_from_str")]
    gateway_rollout: u8,
}

fn u8_from_str<'de, D>(deserializer: D) -> Result<u8, D::Error>
where
    D: serde::Deserializer<'de>,
{
    String::deserialize(deserializer)?
        .parse()
        .map_err(serde::de::Error::custom)
}

fn fetch_releases() -> Result<Releases> {
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();

    let body = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            reqwest::Client::builder()
                .timeout(Duration::from_secs(30))
                .user_agent(format!("Firezone Gateway/{}", env!("CARGO_PKG_VERSION")))
                .build()?
                .get(RELEASES_URL)
                .send()
                .await?
                .error_for_status()?
                .text()
                .await
        })
        .with_context(|| format!("Failed to fetch `{RELEASES_URL}`"))?;

    serde_json::from_str(&body).with_context(|| format!("Failed to parse `{RELEASES_URL}`"))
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
    fn parses_releases_with_string_rollout() {
        let releases =
            serde_json::from_str::<Releases>(r#"{"gateway":"1.6.9","gateway_rollout":"10"}"#)
                .unwrap();

        assert_eq!(releases.gateway, Version::new(1, 6, 9));
        assert_eq!(releases.gateway_rollout, 10);
    }

    #[test]
    fn missing_rollout_is_zero() {
        let releases = serde_json::from_str::<Releases>(r#"{"gateway":"1.6.9"}"#).unwrap();

        assert_eq!(releases.gateway_rollout, 0);
    }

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
            "Version 1.6.9 is being rolled out gradually and has not reached this Gateway yet"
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
