//! Staged rollouts of new releases, shared by all Firezone apps that upgrade themselves.

#![cfg_attr(test, allow(clippy::unwrap_used))]

use std::time::Duration;

use anyhow::{Context as _, Result};
use semver::Version;
use serde::Deserialize;
use sha2::{Digest as _, Sha256};

pub const RELEASES_URL: &str = "https://rest-api.firezone.dev/releases";

#[derive(Debug, Clone, Copy)]
pub enum Component {
    Gateway,
    Gui,
}

/// The latest release of a [`Component`] and how far its staged rollout has progressed.
#[derive(Debug, PartialEq)]
pub struct Release {
    pub version: Version,
    /// Percentage of devices that should upgrade to `version`.
    pub rollout: u8,
}

/// Fetches the latest release of `component` from [`RELEASES_URL`].
pub async fn fetch_latest(component: Component, user_agent: &str) -> Result<Release> {
    let response = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .user_agent(user_agent)
        .build()?
        .get(RELEASES_URL)
        .header("Accept", "application/json")
        .send()
        .await
        .and_then(|response| response.error_for_status())
        .with_context(|| format!("Failed to fetch `{RELEASES_URL}`"))?
        .json::<Releases>()
        .await
        .with_context(|| format!("Failed to parse `{RELEASES_URL}`"))?;

    response.latest(component)
}

#[derive(Debug, Deserialize)]
struct Releases {
    gateway: Option<Version>,
    #[serde(default, deserialize_with = "u8_from_number_or_string")]
    gateway_rollout: u8,
    gui: Option<Version>,
    #[serde(default, deserialize_with = "u8_from_number_or_string")]
    gui_rollout: u8,
}

impl Releases {
    fn latest(self, component: Component) -> Result<Release> {
        let (version, rollout) = match component {
            Component::Gateway => (self.gateway, self.gateway_rollout),
            Component::Gui => (self.gui, self.gui_rollout),
        };
        let version = version
            .with_context(|| format!("`{RELEASES_URL}` has no release for {component:?}"))?;

        Ok(Release { version, rollout })
    }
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

/// Places a device in one of 100 buckets, independently for each version.
pub fn bucket(device_id: &str, version: &Version) -> u8 {
    let hash = Sha256::digest(format!("{device_id}/{version}"));
    let bucket = u16::from_be_bytes([hash[0], hash[1]]) % 100;

    bucket as u8
}

/// Whether a rollout at `rollout_percent` includes the device in `bucket`.
pub fn includes(rollout_percent: u8, bucket: u8) -> bool {
    bucket < rollout_percent
}

#[cfg(test)]
mod tests {
    use super::*;

    fn latest(json: &str, component: Component) -> Result<Release> {
        serde_json::from_str::<Releases>(json)?.latest(component)
    }

    #[test]
    fn parses_string_and_number_rollout() {
        let json = r#"{"gateway":"1.6.9","gateway_rollout":"10","gui":"1.5.9","gui_rollout":25}"#;

        assert_eq!(
            latest(json, Component::Gateway).unwrap(),
            Release {
                version: Version::new(1, 6, 9),
                rollout: 10
            }
        );
        assert_eq!(
            latest(json, Component::Gui).unwrap(),
            Release {
                version: Version::new(1, 5, 9),
                rollout: 25
            }
        );
    }

    #[test]
    fn missing_rollout_is_zero() {
        let json = r#"{"apple":"1.2.3","gui":"1.5.9","gateway":"1.4.19"}"#;

        assert_eq!(latest(json, Component::Gateway).unwrap().rollout, 0);
        assert_eq!(latest(json, Component::Gui).unwrap().rollout, 0);
    }

    #[test]
    fn missing_component_is_an_error() {
        let json = r#"{"apple":"1.2.3","android":"1.2.4"}"#;

        assert!(latest(json, Component::Gui).is_err());
    }

    #[test]
    fn bucket_is_deterministic_and_in_range() {
        for i in 0..1000 {
            let device_id = format!("device-{i}");
            let bucket = bucket(&device_id, &Version::new(1, 5, 9));

            assert!(bucket < 100);
            assert_eq!(bucket, super::bucket(&device_id, &Version::new(1, 5, 9)));
        }
    }

    #[test]
    fn bucket_depends_on_version() {
        let differs = (0..100).any(|i| {
            let device_id = format!("device-{i}");

            bucket(&device_id, &Version::new(1, 5, 9))
                != bucket(&device_id, &Version::new(1, 5, 10))
        });

        assert!(differs);
    }

    #[test]
    fn includes_buckets_below_percentage() {
        assert!(!includes(0, 0));
        assert!(includes(1, 0));
        assert!(!includes(10, 10));
        assert!(includes(100, 99));
    }
}
