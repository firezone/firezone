//! Staged rollouts of new releases, shared by all Firezone apps that update themselves.

use semver::Version;
use sha2::{Digest as _, Sha256};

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
