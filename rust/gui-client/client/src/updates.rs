//! Module to check the Firezone API for new releases

use anyhow::{Context, Result};
use rand::RngExt as _;
use semver::Version;
use serde::Deserialize;
use sha2::{Digest as _, Sha256};
use std::{str::FromStr, time::Duration};

const BASE_URL: &str = "https://www.firezone.dev";
const RELEASES_URL: &str = "https://rest-api.firezone.dev/releases";

/// Response from the releases endpoint
#[derive(Debug, Deserialize)]
struct ApiReleasesResponse {
    gui: Version,
    /// Percentage of devices that should update to `gui`.
    #[serde(default, deserialize_with = "u8_from_number_or_string")]
    gui_rollout: u8,
}

fn u8_from_number_or_string<'de, D>(deserializer: D) -> Result<u8, D::Error>
where
    D: serde::Deserializer<'de>,
{
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum NumberOrString {
        Number(u8),
        String(String),
    }

    match NumberOrString::deserialize(deserializer)? {
        NumberOrString::Number(n) => Ok(n),
        NumberOrString::String(s) => s.parse().map_err(serde::de::Error::custom),
    }
}

/// Checks for newer releases on a schedule.
pub(crate) struct Notifier {
    fsm: Checker,
    interval: tokio::time::Interval,
    interval_in_seconds: u64,
}

impl Notifier {
    /// Checks once a day, the first time after a random part of that day.
    pub(crate) fn daily(current_version: Version, device_id: String) -> Self {
        Self::new(
            current_version,
            Rollout::Device(device_id),
            86_400,
            State::WaitRandom,
        )
    }

    /// Checks right away and then every 30 seconds, ignoring the staged rollout.
    pub(crate) fn debug(current_version: Version) -> Self {
        Self::new(current_version, Rollout::All, 30, State::CheckNetwork)
    }

    fn new(
        current_version: Version,
        rollout: Rollout,
        interval_in_seconds: u64,
        first: State,
    ) -> Self {
        let mut interval = tokio::time::interval(Duration::from_secs(interval_in_seconds));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        // Discard the first interval, which always elapses instantly
        interval.reset();

        let mut fsm = Checker::new(current_version, rollout);
        fsm.state = first;

        Self {
            fsm,
            interval,
            interval_in_seconds,
        }
    }

    /// Checks until the version to offer changes and returns it.
    ///
    /// Skips the checks for which `checks_allowed` returns `false`.
    pub(crate) async fn next(&mut self, checks_allowed: impl Fn() -> bool) -> Option<Version> {
        loop {
            match self.fsm.poll() {
                Event::CheckNetwork if !checks_allowed() => {}
                Event::CheckNetwork => {
                    tracing::debug!("CheckNetwork");
                    match check().await {
                        Ok(response) => self.fsm.handle_check(response.gui, response.gui_rollout),
                        Err(e) => tracing::debug!("Couldn't check for update: {e:#}"),
                    }
                }
                Event::WaitInterval => {
                    tracing::debug!("WaitInterval");
                    self.interval.tick().await;
                }
                Event::WaitRandom => {
                    tracing::debug!("WaitRandom");
                    let rand_time = rand::rng().random_range(0..self.interval_in_seconds);
                    tokio::time::sleep(Duration::from_secs(rand_time)).await;
                    // Discard the first interval, which always elapses instantly
                    self.interval.reset();
                }
                Event::Notify(notification) => {
                    tracing::debug!("Notify");
                    return notification;
                }
            }
        }
    }

    /// Offers `version` as if a check had just found it, rolled out to all devices.
    pub(crate) fn offer(&mut self, version: Version) {
        self.fsm.handle_check(version, 100);
    }

    /// Returns the last version again after the next check, even if it is unchanged.
    pub(crate) fn retry(&mut self) {
        self.fsm.notification = None;
    }
}

struct Checker {
    ours: Version,
    rollout: Rollout,
    state: State,
    /// The last version we offered
    notification: Option<Version>,
    /// Have we changed our desired notification since we last told the GUI about it?
    notification_dirty: bool,
}

#[derive(Debug, PartialEq)]
enum Event {
    /// Check the latest version from the Firezone API.
    CheckNetwork,
    /// Wait approximately a day using `tokio::time::interval`.
    WaitInterval,
    /// Wait a random amount of time up to the full interval, to avoid the thundering herd problem. This is only used at startup.
    WaitRandom,
    /// Set / clear a GUI notification.
    Notify(Option<Version>),
}

enum Rollout {
    /// Offer a version once the rollout percentage covers this device ID.
    Device(String),
    /// Offer every version regardless of the rollout percentage.
    All,
}

enum State {
    /// Need to check the network.
    CheckNetwork,
    /// Need to wait before the next network check.
    WaitInterval,
    /// Need to wait a random time before the first network check
    WaitRandom,
}

impl Checker {
    fn new(ours: Version, rollout: Rollout) -> Self {
        Self {
            ours,
            rollout,
            state: State::WaitRandom,
            notification: None,
            notification_dirty: false,
        }
    }

    /// Call this when we just checked the network
    fn handle_check(&mut self, version: Version, rollout_percent: u8) {
        let desired = (version > self.ours && self.is_rolled_out(&version, rollout_percent))
            .then_some(version);

        if desired != self.notification {
            self.notification = desired;
            self.notification_dirty = true;
        }
    }

    fn is_rolled_out(&self, version: &Version, rollout_percent: u8) -> bool {
        let device_id = match &self.rollout {
            Rollout::Device(device_id) => device_id,
            Rollout::All => return true,
        };
        let bucket = rollout_bucket(device_id, version);

        if bucket >= rollout_percent {
            tracing::debug!(%version, %bucket, %rollout_percent, "Newer version is not rolled out to this device yet");
            return false;
        }

        true
    }

    #[must_use]
    fn poll(&mut self) -> Event {
        if self.notification_dirty {
            self.notification_dirty = false;
            return Event::Notify(self.notification.clone());
        }
        match self.state {
            State::CheckNetwork => {
                self.state = State::WaitInterval;
                Event::CheckNetwork
            }
            State::WaitInterval => {
                self.state = State::CheckNetwork;
                Event::WaitInterval
            }
            State::WaitRandom => {
                self.state = State::CheckNetwork;
                Event::WaitRandom
            }
        }
    }
}

/// Places a device in one of 100 buckets, independently for each version.
fn rollout_bucket(device_id: &str, version: &Version) -> u8 {
    let hash = Sha256::digest(format!("{device_id}/{version}"));
    let bucket = u16::from_be_bytes([hash[0], hash[1]]) % 100;

    bucket as u8
}

/// Returns the latest release, even if ours is already newer
async fn check() -> Result<ApiReleasesResponse> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()?;
    let arch = std::env::consts::ARCH;
    let os = std::env::consts::OS;

    let user_agent = format!("Firezone Client/{} ({os}; {arch})", current_version()?);

    let response = client
        .get(RELEASES_URL)
        .header("User-Agent", &user_agent)
        .header("Accept", "application/json")
        .send()
        .await?;

    let response_status = response.status();

    if !response_status.is_success() {
        anyhow::bail!("HTTP status: {response_status} from API URL `{RELEASES_URL}`");
    }

    let api_response: ApiReleasesResponse = response
        .json()
        .await
        .context("Failed to parse JSON response from releases endpoint")?;
    tracing::debug!(version = %api_response.gui, rollout = %api_response.gui_rollout, "Latest GUI version from API");

    Ok(api_response)
}

pub(crate) fn download_url(version: &Version) -> Result<url::Url> {
    let arch = std::env::consts::ARCH;
    let url = url::Url::parse(&format!(
        "{BASE_URL}/dl/firezone-client-gui-windows/{version}/{arch}"
    ))
    .context("Failed to construct download URL")?;

    Ok(url)
}

pub(crate) fn current_version() -> Result<Version> {
    Version::from_str(env!("CARGO_PKG_VERSION")).context("Impossible, our version is invalid")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checker_happy_path() {
        let mut fsm = Checker::new(Version::new(1, 0, 0), Rollout::All);
        // After our initial random sleep we always check the network
        assert_eq!(fsm.poll(), Event::WaitRandom);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // We check the network and the network's down, so do nothing

        // After network checks we always sleep a full interval
        assert_eq!(fsm.poll(), Event::WaitInterval);

        // Back to step 1
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // We're on the latest version, so do nothing
        fsm.handle_check(v(1, 0, 0), 100);
        assert_eq!(fsm.poll(), Event::WaitInterval);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // There's a new version, so tell the UI
        fsm.handle_check(v(1, 0, 1), 100);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 1))));
        assert_eq!(fsm.poll(), Event::WaitInterval);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // We already told the UI about this version, don't tell it again.
        fsm.handle_check(v(1, 0, 1), 100);
        assert_eq!(fsm.poll(), Event::WaitInterval);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // There's an even newer version, so tell the UI
        fsm.handle_check(v(1, 0, 2), 100);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 2))));
    }

    #[test]
    fn checker_rollback() {
        let mut fsm = Checker::new(Version::new(1, 0, 0), Rollout::All);
        assert_eq!(fsm.poll(), Event::WaitRandom);

        // We first hear about 1.0.2 and notify for that
        assert_eq!(fsm.poll(), Event::CheckNetwork);
        fsm.handle_check(v(1, 0, 2), 100);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 2))));
        assert_eq!(fsm.poll(), Event::WaitInterval);

        // Then we hear it's actually just 1.0.1, we still notify
        assert_eq!(fsm.poll(), Event::CheckNetwork);
        fsm.handle_check(v(1, 0, 1), 100);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 1))));
        assert_eq!(fsm.poll(), Event::WaitInterval);

        // When we hear about 1.0.2 again, we notify again.
        assert_eq!(fsm.poll(), Event::CheckNetwork);
        fsm.handle_check(v(1, 0, 2), 100);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 2))));
        assert_eq!(fsm.poll(), Event::WaitInterval);

        // But if we hear about 1.0.0, our own version, we remove the notification
        assert_eq!(fsm.poll(), Event::CheckNetwork);
        fsm.handle_check(v(1, 0, 0), 100);
        assert_eq!(fsm.poll(), Event::Notify(None));
        assert_eq!(fsm.poll(), Event::WaitInterval);
    }

    #[test]
    fn checker_ignores_older_release() {
        let mut fsm = Checker::new(Version::new(1, 0, 1), Rollout::All);
        assert_eq!(fsm.poll(), Event::WaitRandom);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        // The API may advertise an older release than ours, e.g. right after we shipped a new one; don't notify.
        fsm.handle_check(v(1, 0, 0), 100);
        assert_eq!(fsm.poll(), Event::WaitInterval);
    }

    #[test]
    fn checker_offers_version_once_rollout_covers_device() {
        let device_id = "device".to_owned();
        let bucket = rollout_bucket(&device_id, &v(1, 0, 1));
        let mut fsm = Checker::new(Version::new(1, 0, 0), Rollout::Device(device_id));
        assert_eq!(fsm.poll(), Event::WaitRandom);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        fsm.handle_check(v(1, 0, 1), bucket);
        assert_eq!(fsm.poll(), Event::WaitInterval);
        assert_eq!(fsm.poll(), Event::CheckNetwork);

        fsm.handle_check(v(1, 0, 1), bucket + 1);
        assert_eq!(fsm.poll(), Event::Notify(Some(v(1, 0, 1))));
    }

    #[test]
    fn rollout_bucket_is_deterministic_and_in_range() {
        for i in 0..1000 {
            let device_id = format!("device-{i}");
            let bucket = rollout_bucket(&device_id, &v(1, 5, 9));

            assert!(bucket < 100);
            assert_eq!(bucket, rollout_bucket(&device_id, &v(1, 5, 9)));
        }
    }

    #[test]
    fn rollout_bucket_depends_on_version() {
        let differs = (0..100).any(|i| {
            let device_id = format!("device-{i}");

            rollout_bucket(&device_id, &v(1, 5, 9)) != rollout_bucket(&device_id, &v(1, 5, 10))
        });

        assert!(differs);
    }

    fn v(major: u64, minor: u64, patch: u64) -> Version {
        Version::new(major, minor, patch)
    }

    #[test]
    fn api_releases_response_parsing() {
        // Test that we can parse a valid JSON response with the "gui" field
        let json_str = r#"{"apple":"1.2.3","android":"1.2.4","gui":"1.5.9","headless":"1.5.6","gateway":"1.4.19"}"#;
        let response: ApiReleasesResponse = serde_json::from_str(json_str).unwrap();

        assert_eq!(response.gui, Version::new(1, 5, 9));
        assert_eq!(response.gui_rollout, 0);
    }

    #[test]
    fn api_releases_response_rollout_parsing() {
        let json_str = r#"{"gui":"1.5.9","gui_rollout":"25"}"#;
        let response: ApiReleasesResponse = serde_json::from_str(json_str).unwrap();

        assert_eq!(response.gui_rollout, 25);

        let json_str = r#"{"gui":"1.5.9","gui_rollout":25}"#;
        let response: ApiReleasesResponse = serde_json::from_str(json_str).unwrap();

        assert_eq!(response.gui_rollout, 25);
    }

    #[test]
    fn api_releases_response_missing_gui_field() {
        // Test that we handle missing "gui" field appropriately
        let json_str = r#"{"apple":"1.2.3","android":"1.2.4"}"#;
        let result: Result<ApiReleasesResponse, _> = serde_json::from_str(json_str);

        assert!(result.is_err());
    }

    #[test]
    fn download_url_construction() {
        assert_eq!(
            download_url(&Version::new(1, 5, 9)).unwrap().as_str(),
            format!(
                "https://www.firezone.dev/dl/firezone-client-gui-windows/1.5.9/{}",
                std::env::consts::ARCH
            )
        );
    }
}
