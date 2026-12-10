//! Message types that are used by both the gateway and client.

use std::collections::{BTreeMap, BTreeSet};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use connlib_model::{ClientId, RelayId, ResourceId};
use dns_types::{DoHUrl, DomainName};
use ip_network::IpNetwork;
use secrecy::SecretString;
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use std::ops::RangeInclusive;

pub mod client;
pub mod gateway;
mod key;

pub use flow_tracker::IngestToken;
pub use key::{Key, SecretKey};

/// An active authorization: `client_id` may access `resource_id` until `expires_at`.
#[serde_as]
#[derive(Debug, Deserialize, Clone, PartialEq, Eq)]
pub struct Authorization {
    pub client_id: ClientId,
    pub resource_id: ResourceId,
    #[serde(with = "jiff::fmt::serde::timestamp::second::required")]
    pub expires_at: jiff::Timestamp,
}

/// Group the authorizations of an `init` message by client, for resyncing
/// against the currently connected peers.
pub fn group_authorizations_by_client(
    authorizations: &[Authorization],
) -> BTreeMap<ClientId, BTreeSet<ResourceId>> {
    authorizations.iter().fold(
        BTreeMap::new(),
        |mut grouped,
         Authorization {
             client_id,
             resource_id,
             ..
         }| {
            grouped.entry(*client_id).or_default().insert(*resource_id);
            grouped
        },
    )
}

/// Represents a wireguard peer.
#[derive(Debug, Deserialize, Serialize, Clone)]
pub struct Peer {
    /// Keepalive: How often to send a keep alive message.
    pub persistent_keepalive: Option<u16>,
    /// Peer's public key.
    pub public_key: Key,
    /// Peer's Ipv4 (only 1 ipv4 per peer for now and mandatory).
    pub ipv4: Ipv4Addr,
    /// Peer's Ipv6 (only 1 ipv6 per peer for now and mandatory).
    pub ipv6: Ipv6Addr,
    /// Preshared key for the given peer.
    pub preshared_key: SecretKey,
}

impl Peer {
    pub fn ips(&self) -> Vec<IpNetwork> {
        vec![self.ipv4.into(), self.ipv6.into()]
    }
}

impl PartialEq for Peer {
    fn eq(&self, other: &Self) -> bool {
        self.persistent_keepalive.eq(&other.persistent_keepalive)
            && self.public_key.eq(&other.public_key)
            && self.ipv4.eq(&other.ipv4)
            && self.ipv6.eq(&other.ipv6)
    }
}

#[derive(Debug, Deserialize, Serialize, Clone, Hash, PartialEq, Eq)]
pub struct DomainResponse {
    pub domain: DomainName,
    pub address: Vec<IpAddr>,
}

#[derive(Debug, Deserialize, Serialize, Clone, PartialEq, Eq, Hash)]
pub struct IceCredentials {
    pub username: String,
    pub password: String,
}

impl From<IceCredentials> for snownet::Credentials {
    fn from(value: IceCredentials) -> Self {
        Self {
            username: value.username,
            password: value.password,
        }
    }
}

#[derive(Debug, Deserialize, Serialize, Clone, Copy, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub enum IceRole {
    Controlling,
    Controlled,
}

impl From<IceRole> for snownet::IceRole {
    fn from(value: IceRole) -> snownet::IceRole {
        match value {
            IceRole::Controlling => snownet::IceRole::Controlling,
            IceRole::Controlled => snownet::IceRole::Controlled,
        }
    }
}

/// How the portal made the secrets in an authorization message.
///
/// A missing `psk_mode` is [`PskMode::Portal`], so messages from before device-derived keys
/// parse as they always have.
#[derive(Debug, Deserialize, Default, Clone, Copy, PartialEq, Eq)]
pub enum PskMode {
    /// The message carries the preshared key and both ICE credentials.
    #[default]
    #[serde(rename = "portal")]
    Portal,
    /// The message carries the peer's PSK public key, and both sides derive the rest.
    #[serde(rename = "device_v1")]
    DeviceV1,
    /// A mode this binary doesn't implement.
    #[serde(other)]
    Unknown,
}

/// The secrets for one connection, as an authorization message carries them.
pub enum PeerSecrets {
    Portal {
        preshared_key: SecretKey,
        local: IceCredentials,
        remote: IceCredentials,
    },
    DeviceV1 {
        peer_psk_public_key: snownet::PskPublicKey,
    },
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum SecretsError {
    #[error("Authorization is missing the secrets for its PSK mode")]
    Missing,
    #[error("Authorization uses a PSK mode this binary doesn't implement")]
    UnsupportedMode,
}

impl PeerSecrets {
    /// Picks the secrets the message's `psk_mode` calls for.
    ///
    /// Fields that the mode doesn't use are ignored.
    pub fn from_message(
        mode: PskMode,
        preshared_key: Option<SecretKey>,
        local: Option<IceCredentials>,
        remote: Option<IceCredentials>,
        psk_public_key: Option<Key>,
    ) -> Result<Self, SecretsError> {
        match mode {
            PskMode::Portal => Ok(Self::Portal {
                preshared_key: preshared_key.ok_or(SecretsError::Missing)?,
                local: local.ok_or(SecretsError::Missing)?,
                remote: remote.ok_or(SecretsError::Missing)?,
            }),
            PskMode::DeviceV1 => Ok(Self::DeviceV1 {
                peer_psk_public_key: snownet::PskPublicKey(
                    psk_public_key.ok_or(SecretsError::Missing)?.0,
                ),
            }),
            PskMode::Unknown => Err(SecretsError::UnsupportedMode),
        }
    }
}

/// Capabilities of a snownet implementation.
///
/// Reported by clients and gateways to the portal on connect. The portal
/// intersects capabilities across both sides of each connection and re-emits
/// the negotiated set with each gateway/client authorization message.
///
/// New fields must always be added with a `false`-equivalent default so older
/// peers that don't send them deserialize as "feature not supported", and
/// existing fields must never be repurposed.
#[derive(Debug, Default, Copy, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct SnownetCapabilities {
    /// The implementation can negotiate connections without ICE.
    #[serde(rename = "iceless")]
    pub frostlink: bool,
}

impl SnownetCapabilities {
    /// Capabilities of the local snownet implementation, hard-coded at compile time.
    pub const LOCAL: Self = Self { frostlink: true };
}

/// Represents a wireguard interface configuration.
///
/// Note that the ips are /32 for ipv4 and /128 for ipv6.
/// This is done to minimize collisions and we update the routing table manually.
#[derive(Debug, Deserialize, Serialize, Clone, PartialEq, Eq)]
pub struct Interface {
    /// Interface's Ipv4.
    pub ipv4: Ipv4Addr,
    /// Interface's Ipv6.
    pub ipv6: Ipv6Addr,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[serde(default)]
    pub upstream_do53: Vec<UpstreamDo53>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[serde(default)]
    pub upstream_doh: Vec<UpstreamDoH>,
    #[serde(default)]
    pub search_domain: Option<DomainName>,
}

impl Interface {
    pub fn upstream_do53(&self) -> Vec<IpAddr> {
        self.upstream_do53.iter().map(|u| u.ip).collect()
    }

    pub fn upstream_doh(&self) -> Vec<DoHUrl> {
        self.upstream_doh.iter().map(|u| u.url.clone()).collect()
    }
}

#[derive(Debug, Deserialize, Serialize, Clone, PartialEq, Eq)]
pub struct UpstreamDo53 {
    pub ip: IpAddr,
}

/// Flow-log upload configuration the portal always sends as part of `init`.
///
/// [`IngestToken`]s arrive with every authorization regardless; whether an
/// authorization's flow logs are spooled for upload is decided per token by
/// its `uploads_enabled` claim.
#[derive(Debug, Deserialize, Clone)]
pub struct FlowLogsConfig {
    /// Base URL flow logs are POSTed to.
    pub api_url: String,
    /// How often, in seconds, to upload batched flow logs. `0` disables uploads.
    pub upload_interval_secs: u64,
    /// Maximum flow-log records per upload request. `0` uses the default.
    pub upload_batch_size: u64,
}

impl FlowLogsConfig {
    pub fn upload_enabled(&self) -> bool {
        self.upload_interval_secs > 0
    }
}

/// Where and how often to export OTLP metrics, sent by the portal in `init` and as `metrics_config`.
#[derive(Debug, Deserialize, Clone)]
pub struct MetricsConfig {
    /// URL the metrics are POSTed to; `None` means exporting is off.
    pub endpoint: Option<String>,
    pub export_interval_secs: u64,
    /// Authorizes the export; `None` means exporting is off.
    pub token: Option<SecretString>,
    /// Name patterns of the metrics the token allows, where `*` matches any run of characters.
    #[serde(default)]
    pub patterns: Vec<String>,
}

#[derive(Debug, Deserialize, Serialize, Clone, PartialEq, Eq)]
pub struct UpstreamDoH {
    pub url: DoHUrl,
}

/// A single relay
#[derive(Debug, Deserialize, Clone, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Relay {
    /// STUN type of relay
    Stun(Stun),
    /// TURN type of relay
    Turn(Turn),
}

/// Represent a TURN relay
#[derive(Debug, Deserialize, Clone, PartialEq, Eq)]
pub struct Turn {
    pub id: RelayId,
    //// Expire time of the username/password in unix millisecond timestamp UTC
    #[serde(with = "jiff::fmt::serde::timestamp::second::required")]
    pub expires_at: jiff::Timestamp,
    /// Address of the relay
    pub addr: SocketAddr,
    /// Username for the relay
    pub username: String,
    // TODO: SecretString
    /// Password for the relay
    pub password: String,
}

/// Stun kind of relay
#[derive(Debug, Deserialize, Clone, PartialEq, Eq)]
pub struct Stun {
    pub id: RelayId,

    /// Address for the relay
    pub addr: SocketAddr,
}

/// A update to the presence of several relays.
#[derive(Debug, Deserialize, Clone, PartialEq, Eq)]
pub struct RelaysPresence {
    /// These relays have disconnected from the portal. We need to stop using them.
    pub disconnected_ids: Vec<RelayId>,
    /// These relays are still online. We can/should use these.
    pub connected: Vec<Relay>,
}

#[derive(Debug, Deserialize, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[serde(tag = "protocol", rename_all = "snake_case")]
pub enum Filter {
    Udp(PortRange),
    Tcp(PortRange),
    Icmp,
}

/// Reports filters that were discarded because they failed to deserialize.
///
/// The portal validates filters on write, so a malformed one means it is buggy
/// or compromised. Traffic keeps flowing, hence `WARN` rather than `ERROR`.
pub(crate) struct WarnOnInvalidFilter;

impl serde_with::InspectError for WarnOnInvalidFilter {
    fn inspect_error(error: impl serde::de::Error) {
        tracing::warn!(%error, "Ignoring invalid filter");
    }
}

/// An inclusive range of ports.
///
/// The range is guaranteed to start at or before it ends, which makes it safe to
/// hand to collections that reject inverted ranges.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PortRange(RangeInclusive<u16>);

impl PortRange {
    /// Returns the range covering `start` to `end`, or `None` if `start` is after `end`.
    pub fn new(start: u16, end: u16) -> Option<Self> {
        if start > end {
            return None;
        }

        Some(Self(start..=end))
    }

    /// Returns the range covering exactly `port`.
    pub fn single(port: u16) -> Self {
        Self(port..=port)
    }

    pub fn as_range(&self) -> &RangeInclusive<u16> {
        &self.0
    }

    pub fn to_range(&self) -> RangeInclusive<u16> {
        self.0.clone()
    }

    pub fn start(&self) -> u16 {
        *self.0.start()
    }

    pub fn end(&self) -> u16 {
        *self.0.end()
    }
}

impl TryFrom<RangeInclusive<u16>> for PortRange {
    type Error = InvertedPortRange;

    fn try_from(range: RangeInclusive<u16>) -> Result<Self, Self::Error> {
        let range = Self::new(*range.start(), *range.end()).ok_or(InvertedPortRange)?;

        Ok(range)
    }
}

impl From<PortRange> for RangeInclusive<u16> {
    fn from(range: PortRange) -> Self {
        range.0
    }
}

#[derive(Debug, thiserror::Error)]
#[error("port range starts after it ends")]
pub struct InvertedPortRange;

// `RangeInclusive` is deliberately not ordered, yet resources need to be sorted.
impl Ord for PortRange {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        (self.start(), self.end()).cmp(&(other.start(), other.end()))
    }
}

impl PartialOrd for PortRange {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl<'de> Deserialize<'de> for PortRange {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        #[derive(Deserialize)]
        struct Wire {
            #[serde(default = "min_port")]
            port_range_start: u16,
            #[serde(default = "max_port")]
            port_range_end: u16,
        }

        let Wire {
            port_range_start,
            port_range_end,
        } = Wire::deserialize(deserializer)?;

        let range = PortRange::new(port_range_start, port_range_end).ok_or_else(|| {
            serde::de::Error::custom(format!(
                "port range {port_range_start}-{port_range_end} starts after it ends"
            ))
        })?;

        Ok(range)
    }
}

// Note: these 2 functions are needed since serde doesn't yet support default_value
// see serde-rs/serde#368
fn min_port() -> u16 {
    0
}

fn max_port() -> u16 {
    u16::MAX
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inverted_port_range_cannot_be_built() {
        assert!(PortRange::new(100, 50).is_none());
        assert!(PortRange::new(50, 100).is_some());
        assert_eq!(PortRange::single(50), PortRange::new(50, 50).unwrap());
        assert!(PortRange::new(50, 50).is_some());
    }

    #[test]
    fn port_range_converts_to_and_from_a_range() {
        assert_eq!(
            PortRange::try_from(50..=100).unwrap(),
            PortRange::new(50, 100).unwrap()
        );
        let (start, end) = (100, 50); // A literal reversed range trips a lint.
        assert!(PortRange::try_from(start..=end).is_err());
        assert_eq!(RangeInclusive::from(PortRange::single(53)), 53..=53);
    }

    #[test]
    fn inverted_port_range_fails_to_deserialize() {
        let msg = r#"{ "protocol": "tcp", "port_range_start": 100, "port_range_end": 50 }"#;

        let error = serde_json::from_str::<Filter>(msg).unwrap_err();

        assert!(error.to_string().contains("starts after it ends"));
    }

    #[test]
    fn turn_expires_at_deserializes_from_unix_seconds() {
        let json = r#"{ "type": "turn", "id": "0a133356-7a9e-4b9a-b413-0d95a5720fd8", "username": "user", "password": "pass", "addr": "172.28.0.101:3478", "expires_at": 1719367575 }"#;

        let Relay::Turn(turn) = serde_json::from_str::<Relay>(json).unwrap() else {
            panic!("expected TURN relay");
        };

        assert_eq!(
            turn.expires_at,
            "2024-06-26T02:06:15Z".parse::<jiff::Timestamp>().unwrap()
        );
    }

    #[test]
    fn flow_logs_config_ignores_unknown_fields() {
        let json = r#"{ "api_url": "https://api.firezone.dev", "upload_interval_secs": 60, "upload_batch_size": 1000, "future_field": true }"#;
        let config: FlowLogsConfig = serde_json::from_str(json).unwrap();

        assert!(config.upload_enabled());
    }

    #[test]
    fn psk_mode_parses_known_and_unknown_values() {
        for (json, expected) in [
            (r#""portal""#, PskMode::Portal),
            (r#""device_v1""#, PskMode::DeviceV1),
            (r#""device_v2""#, PskMode::Unknown),
            (r#""device""#, PskMode::Unknown),
            (r#""""#, PskMode::Unknown),
        ] {
            assert_eq!(
                serde_json::from_str::<PskMode>(json).unwrap(),
                expected,
                "{json}"
            );
        }
    }

    #[test]
    fn peer_secrets_need_what_their_mode_uses() {
        let psk = || Some(SecretKey::init_with(|| Key([1; 32])));
        let creds = || {
            Some(IceCredentials {
                username: "user".to_owned(),
                password: "password".to_owned(),
            })
        };
        let key = Some(Key([2; 32]));

        assert!(matches!(
            PeerSecrets::from_message(PskMode::Portal, psk(), creds(), creds(), None),
            Ok(PeerSecrets::Portal { .. })
        ));
        assert!(matches!(
            PeerSecrets::from_message(PskMode::DeviceV1, None, None, None, key),
            Ok(PeerSecrets::DeviceV1 { peer_psk_public_key }) if peer_psk_public_key.0 == [2; 32]
        ));
        // Fields the mode doesn't use are ignored.
        assert!(matches!(
            PeerSecrets::from_message(PskMode::Portal, psk(), creds(), creds(), key),
            Ok(PeerSecrets::Portal { .. })
        ));
        assert!(matches!(
            PeerSecrets::from_message(PskMode::DeviceV1, psk(), creds(), creds(), key),
            Ok(PeerSecrets::DeviceV1 { .. })
        ));

        for missing in [
            PeerSecrets::from_message(PskMode::Portal, None, creds(), creds(), key),
            PeerSecrets::from_message(PskMode::Portal, psk(), None, creds(), key),
            PeerSecrets::from_message(PskMode::Portal, psk(), creds(), None, key),
            PeerSecrets::from_message(PskMode::DeviceV1, psk(), creds(), creds(), None),
        ] {
            assert!(matches!(missing, Err(SecretsError::Missing)));
        }

        assert!(matches!(
            PeerSecrets::from_message(PskMode::Unknown, psk(), creds(), creds(), key),
            Err(SecretsError::UnsupportedMode)
        ));
    }

    #[test]
    fn snownet_capabilities_default_is_all_false() {
        assert_eq!(
            SnownetCapabilities::default(),
            SnownetCapabilities { frostlink: false }
        );
    }

    // Compile-time guard so future edits to `LOCAL` don't accidentally turn
    // off frostlink support without us noticing.
    const _: () = assert!(SnownetCapabilities::LOCAL.frostlink);

    #[test]
    fn snownet_capabilities_deserialize_empty_object_is_default() {
        let caps: SnownetCapabilities = serde_json::from_str("{}").unwrap();
        assert_eq!(caps, SnownetCapabilities::default());
    }

    #[test]
    fn snownet_capabilities_ignores_unknown_fields() {
        let json = r#"{ "iceless": true, "future_feature": true }"#;
        let caps: SnownetCapabilities = serde_json::from_str(json).unwrap();
        assert!(caps.frostlink);
    }
}
