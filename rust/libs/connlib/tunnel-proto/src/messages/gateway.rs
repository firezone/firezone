//! Gateway related messages that are needed within connlib

use crate::messages::{
    Filter, FlowLogsConfig, IceCredentials, IngestToken, Interface, Key, MetricsConfig,
    PeerSecrets, PskMode, Relay, RelaysPresence, SecretKey, SnownetCapabilities,
    WarnOnInvalidFilter,
};
use connlib_model::{ClientId, IceCandidate, RelayId, ResourceId};
use ip_network::IpNetwork;
use serde::{Deserialize, Serialize};
use serde_with::{VecSkipError, serde_as};
use std::{
    collections::BTreeSet,
    net::{Ipv4Addr, Ipv6Addr},
};

pub use crate::messages::Authorization;

/// Description of a resource that maps to a DNS record.
#[serde_as]
#[derive(Debug, Deserialize, Clone)]
pub struct ResourceDescriptionDns {
    /// Resource's id.
    pub id: ResourceId,
    /// Internal resource's domain name.
    pub address: String,
    /// Name of the resource.
    ///
    /// Used only for display.
    pub name: String,

    #[serde_as(as = "VecSkipError<_, WarnOnInvalidFilter>")]
    pub filters: Vec<Filter>,
}

/// Description of a resource that maps to a CIDR.
#[serde_as]
#[derive(Debug, Deserialize, Clone)]
pub struct ResourceDescriptionCidr {
    /// Resource's id.
    pub id: ResourceId,
    /// CIDR that this resource points to.
    pub address: IpNetwork,
    /// Name of the resource.
    ///
    /// Used only for display.
    pub name: String,

    #[serde_as(as = "VecSkipError<_, WarnOnInvalidFilter>")]
    pub filters: Vec<Filter>,
}

/// Description of an Internet resource.
#[derive(Debug, Deserialize, Clone)]
pub struct ResourceDescriptionInternet {
    pub id: ResourceId,
}

#[derive(Debug, Deserialize, Clone)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ResourceDescription {
    Dns(ResourceDescriptionDns),
    Cidr(ResourceDescriptionCidr),
    Internet(ResourceDescriptionInternet),
}

impl ResourceDescription {
    pub fn id(&self) -> ResourceId {
        match self {
            ResourceDescription::Dns(r) => r.id,
            ResourceDescription::Cidr(r) => r.id,
            ResourceDescription::Internet(r) => r.id,
        }
    }

    pub fn filters(&self) -> Vec<Filter> {
        match self {
            ResourceDescription::Dns(r) => r.filters.clone(),
            ResourceDescription::Cidr(r) => r.filters.clone(),
            ResourceDescription::Internet(_) => Vec::default(),
        }
    }
}

// TODO: Should this have a resource?
#[derive(Debug, Deserialize, Clone)]
pub struct InitGateway {
    pub interface: Interface,
    pub relays: Vec<Relay>,
    pub account_slug: String,
    pub authorizations: Vec<Authorization>,
    pub flow_logs: FlowLogsConfig,
}

#[derive(Debug, Deserialize, Serialize, Clone)]
pub struct RemoveResource {
    pub id: ResourceId,
}

#[derive(Debug, Deserialize, Clone)]
pub struct RejectAccess {
    pub client_id: ClientId,
    pub resource_id: ResourceId,
}

/// Sent by the portal when a Client we hold an authorization for reconnected with a new public
/// key, e.g. after a crash that sent no `goodbye`.
#[derive(Debug, Deserialize, Clone)]
pub struct PublicKeyChanged {
    pub client_id: ClientId,
    pub public_key: Key,
}

// These messages are the messages that can be received
// either by a client or a gateway by the client.
#[derive(Debug, Deserialize, Clone)]
#[serde(rename_all = "snake_case", tag = "event", content = "payload")]
pub enum IngressMessages {
    RejectAccess(RejectAccess),
    IceCandidates(ClientIceCandidates),
    InvalidateIceCandidates(ClientIceCandidates),
    Init(InitGateway),
    RelaysPresence(RelaysPresence),
    ResourceUpdated(ResourceDescription),
    CreateAuthorization(CreateAuthorization),
    PublicKeyChanged(PublicKeyChanged),
    MetricsConfig(MetricsConfig),
}

#[derive(Debug, Deserialize, Clone)]
pub struct Client {
    pub id: ClientId,
    pub public_key: Key,
    pub ipv4: Ipv4Addr,
    pub ipv6: Ipv6Addr,
}

#[derive(Debug, Deserialize, Clone)]
#[serde(try_from = "CreateAuthorizationFields")]
pub struct CreateAuthorization {
    pub reference: String,
    pub resource: ResourceDescription,
    pub client: Client,
    pub secrets: PeerSecrets,
    pub expires_at: Option<jiff::Timestamp>,
    pub use_frostlink: bool,
    /// The responder-side ingest token for this flow's logs.
    pub flow_logs_ingest_token: IngestToken,
}

/// The wire format of [`CreateAuthorization`], which spreads the secrets over the message and
/// its `client`.
#[serde_as]
#[derive(Deserialize)]
struct CreateAuthorizationFields {
    #[serde(rename = "ref")]
    reference: String,
    resource: ResourceDescription,
    #[serde(default)]
    psk_mode: PskMode,
    gateway_ice_credentials: Option<IceCredentials>,
    client: ClientFields,
    client_ice_credentials: Option<IceCredentials>,
    #[serde(default, with = "jiff::fmt::serde::timestamp::second::optional")]
    expires_at: Option<jiff::Timestamp>,
    #[serde(rename = "use_iceless")]
    use_frostlink: bool,
    flow_logs_ingest_token: IngestToken,
}

#[derive(Deserialize)]
struct ClientFields {
    #[serde(flatten)]
    client: Client,
    preshared_key: Option<SecretKey>,
    psk_public_key: Option<Key>,
}

impl TryFrom<CreateAuthorizationFields> for CreateAuthorization {
    type Error = serde::de::value::Error;

    fn try_from(fields: CreateAuthorizationFields) -> Result<Self, Self::Error> {
        let secrets = PeerSecrets::from_fields(
            fields.psk_mode,
            fields.client.preshared_key,
            fields.gateway_ice_credentials,
            fields.client_ice_credentials,
            fields.client.psk_public_key,
        )?;

        Ok(Self {
            reference: fields.reference,
            resource: fields.resource,
            client: fields.client.client,
            secrets,
            expires_at: fields.expires_at,
            use_frostlink: fields.use_frostlink,
            flow_logs_ingest_token: fields.flow_logs_ingest_token,
        })
    }
}

/// A client's ice candidate message.
#[derive(Debug, Serialize, Clone, PartialEq)]
pub struct ClientsIceCandidates {
    /// Client's id the ice candidates are meant for
    pub client_ids: Vec<ClientId>,
    /// Actual RTC ice candidates
    pub candidates: BTreeSet<IceCandidate>,
}

/// A client's ice candidate message.
#[serde_with::serde_as]
#[derive(Debug, Deserialize, Clone)]
pub struct ClientIceCandidates {
    /// Client's id the ice candidates came from
    pub client_id: ClientId,
    /// Actual RTC ice candidates
    #[serde_as(as = "serde_with::VecSkipError<_>")]
    pub candidates: Vec<IceCandidate>,
}

// These messages can be sent from a gateway
// to a control pane.
#[derive(Debug, Serialize, Clone, PartialEq)]
#[serde(rename_all = "snake_case", tag = "event", content = "payload")]
pub enum EgressMessages {
    BroadcastIceCandidates(ClientsIceCandidates),
    BroadcastInvalidatedIceCandidates(ClientsIceCandidates),
    AuthorizationCreated {
        #[serde(rename = "ref")]
        reference: String,
        /// This gateway's PSK public key, in device mode only.
        #[serde(skip_serializing_if = "Option::is_none")]
        psk_public_key: Option<Key>,
    },
    NoRelays {
        excluded_relay_ids: Vec<RelayId>,
    },
    SetSnownetCapabilities(SnownetCapabilities),
}

#[cfg(test)]
mod tests {
    use secrecy::ExposeSecret as _;

    use crate::messages::PortRange;

    use super::*;

    #[test]
    fn can_deserialize_udp_filter() {
        let msg = r#"{ "protocol": "udp", "port_range_start": 10, "port_range_end": 20 }"#;
        let expected_filter = Filter::Udp(PortRange::new(10, 20).unwrap());

        let actual_filter = serde_json::from_str(msg).unwrap();

        assert_eq!(expected_filter, actual_filter);
    }

    #[test]
    fn can_deserialize_empty_udp_filter() {
        let msg = r#"{ "protocol": "udp" }"#;
        let expected_filter = Filter::Udp(PortRange::new(0, u16::MAX).unwrap());

        let actual_filter = serde_json::from_str(msg).unwrap();

        assert_eq!(expected_filter, actual_filter);
    }

    #[test]
    fn can_deserialize_tcp_filter() {
        let msg = r#"{ "protocol": "tcp", "port_range_start": 10, "port_range_end": 20 }"#;
        let expected_filter = Filter::Tcp(PortRange::new(10, 20).unwrap());

        let actual_filter = serde_json::from_str(msg).unwrap();

        assert_eq!(expected_filter, actual_filter);
    }

    #[test]
    fn can_deserialize_empty_tcp_filter() {
        let msg = r#"{ "protocol": "tcp" }"#;
        let expected_filter = Filter::Tcp(PortRange::new(0, u16::MAX).unwrap());

        let actual_filter = serde_json::from_str(msg).unwrap();

        assert_eq!(expected_filter, actual_filter);
    }

    #[test]
    fn can_deserialize_icmp_filter() {
        let msg = r#"{ "protocol": "icmp" }"#;
        let expected_filter = Filter::Icmp;

        let actual_filter = serde_json::from_str(msg).unwrap();

        assert_eq!(expected_filter, actual_filter);
    }

    #[test]
    fn skips_inverted_port_range_filter() {
        let msg = r#"{"id":"57f9ebbb-21d5-4f9f-bf86-b25122fc7a43","name":"?.httpbin","type":"dns","address":"?.httpbin","filters":[{"protocol":"tcp","port_range_start":100,"port_range_end":50},{"protocol":"icmp"}]}"#;

        let resource = serde_json::from_str::<ResourceDescription>(msg).unwrap();

        assert_eq!(resource.filters(), vec![Filter::Icmp]);
    }

    /// A resource whose filters are all malformed ends up with no filters at
    /// all, which permits every protocol. The portal validates port ranges on
    /// write, so this only happens if it is compromised or buggy.
    #[test]
    fn resource_with_only_inverted_port_ranges_loses_all_filters() {
        let msg = r#"{"id":"57f9ebbb-21d5-4f9f-bf86-b25122fc7a43","name":"?.httpbin","type":"dns","address":"?.httpbin","filters":[{"protocol":"tcp","port_range_start":100,"port_range_end":50}]}"#;

        let resource = serde_json::from_str::<ResourceDescription>(msg).unwrap();

        assert!(resource.filters().is_empty());
    }

    #[test]
    fn can_deserialize_internet_resource() {
        let resources = r#"[
            {
                "id": "73037362-715d-4a83-a749-f18eadd970e6",
                "type": "cidr",
                "address": "172.172.0.0/16",
                "name": "172.172.0.0/16",
                "filters": []
            },
            {
                "id": "03000143-e25e-45c7-aafb-144990e57dcd",
                "type": "dns",
                "name": "gitlab.mycorp.com",
                "address": "gitlab.mycorp.com",
                "filters": []
            },
            {
                "id": "1106047c-cd5d-4151-b679-96b93da7383b",
                "type": "internet",
                "not": "relevant",
                "some_other": [
                    "field"
                ]
            }
        ]"#;

        serde_json::from_str::<Vec<ResourceDescription>>(resources).unwrap();
    }

    #[test]
    fn can_deserialize_invalidate_ice_candidates_message() {
        let json = r#"{"event":"invalidate_ice_candidates","payload":{"candidates":["candidate:7854631899965427361 1 udp 1694498559 172.28.0.100 47717 typ srflx"],"client_id":"2b1524e6-239e-4570-bc73-70a188e12101"}}"#;

        let message = serde_json::from_str::<IngressMessages>(json).unwrap();

        assert!(matches!(
            message,
            IngressMessages::InvalidateIceCandidates(_)
        ));
    }

    #[test]
    fn can_deserialize_init_message() {
        let json = r#"{"event":"init","payload":{"interface":{"ipv6":"fd00:2021:1111::2c:f6ab","ipv4":"100.115.164.78"},"account_slug":"acme","relays":[],"authorizations":[],"flow_logs":{"api_url":"https://flow-api.firezone.dev","upload_interval_secs":60,"upload_batch_size":1000}}}"#;

        let message = serde_json::from_str::<IngressMessages>(json).unwrap();

        let IngressMessages::Init(init) = message else {
            panic!("expected Init");
        };
        assert_eq!(init.flow_logs.api_url, "https://flow-api.firezone.dev");
        assert_eq!(init.flow_logs.upload_interval_secs, 60);
        assert_eq!(init.flow_logs.upload_batch_size, 1000);
    }

    #[test]
    fn can_deserialize_metrics_config_message() {
        let json = r#"{"event":"metrics_config","payload":{"endpoint":"https://otlp.firezone.dev/v1/metrics","export_interval_secs":30,"token":"metrics-token","patterns":["connlib.*","tunnel.error"]}}"#;

        let message = serde_json::from_str::<IngressMessages>(json).unwrap();

        let IngressMessages::MetricsConfig(config) = message else {
            panic!("expected MetricsConfig");
        };
        assert_eq!(config.export_interval_secs, 30);
        assert_eq!(config.token.unwrap().expose_secret(), "metrics-token");
        assert_eq!(config.patterns, ["connlib.*", "tunnel.error"]);
    }

    #[test]
    fn can_deserialize_resource_updated_message() {
        let json = r#"{"event":"resource_updated","payload":{"id":"57f9ebbb-21d5-4f9f-bf86-b25122fc7a43","name":"?.httpbin","type":"dns","address":"?.httpbin","filters":[{"protocol":"icmp"},{"protocol":"tcp"}]}}"#;

        let message = serde_json::from_str::<IngressMessages>(json).unwrap();

        assert!(matches!(message, IngressMessages::ResourceUpdated(_)));
    }

    #[test]
    fn can_deserialize_relays_presence_message() {
        let json = r#"
        {
            "event": "relays_presence",
            "payload": {
                "disconnected_ids": [
                    "e95f9517-2152-4677-a16a-fbb2687050a3",
                    "b0724bd1-a8cc-4faf-88cd-f21159cfec47"
                ],
                "connected": [
                    {
                        "id": "0a133356-7a9e-4b9a-b413-0d95a5720fd8",
                        "type": "turn",
                        "username": "1719367575:ZQHcVGkdnfgGmcP1",
                        "password": "ZWYiBeFHOJyYq0mcwAXjRpcuXIJJpzWlOXVdxwttrWg",
                        "addr": "172.28.0.101:3478",
                        "expires_at": 1719367575
                    }
                ]
            }
        }
        "#;

        let message = serde_json::from_str::<IngressMessages>(json).unwrap();

        assert!(matches!(message, IngressMessages::RelaysPresence(_)));
    }

    const CREATE_AUTHORIZATION: &str = r#"{"event":"create_authorization","payload":{"client":{"id":"3abd725a-733b-4801-ac16-72f26cd98a24","ipv6":"fd00:2021:1111::f:853b","public_key":"fiAjSBWDgQfD1CFJkTwOf4zg+1QhH0eTT+oLaVIMpH8=","ipv4":"100.93.74.51","preshared_key":"BzPiNE9qszKczZcZzGsyieLYeJ2EQfkfdibls/l3beM="},"resource":{"id":"c7793628-8579-465b-83e3-1a5d4af4db3b","name":"MyCorp Network","type":"cidr","address":"172.20.0.0/16","filters":[]},"actor":{"id":"24eb631e-c529-4182-a746-d99ee66f7426"},"ref":"SFMyNTY.g2gDbQAAAkxnMmdHV0hjVllYQnBRR0Z3YVM1amJIVnpkR1Z5TG14dlkyRnNBQUFEWlFBQUFBQm5FYU9DYUFWWWR4VmhjR2xBWVhCcExtTnNkWE4wWlhJdWJHOWpZV3dBQUFOakFBQUFBR2NSbzRKM0owVnNhWGhwY2k1UWFHOWxibWw0TGxOdlkydGxkQzVXTVM1S1UwOU9VMlZ5YVdGc2FYcGxjbTBBQUFBR1kyeHBaVzUwWVFGaEFHMEFBQUFrWXpjM09UTTJNamd0T0RVM09TMDBOalZpTFRnelpUTXRNV0UxWkRSaFpqUmtZak5pYlFBQUFDQnRTWFZ3TldWUVYwUkRVa1Z3WTNNM2QwaE5VMWREZGxwYWNqQlpTalZCZEhRQUFBQUNkd1pqYkdsbGJuUjBBQUFBQW5jSWRYTmxjbTVoYldWdEFBQUFCR2huZDJoM0NIQmhjM04zYjNKa2JRQUFBQlpxTW1aeGRXWmhkRzQzZUd4eWNuWjJObVp6ZG1WaGR3ZG5ZWFJsZDJGNWRBQUFBQUozQ0hWelpYSnVZVzFsYlFBQUFBUmxhbkYwZHdod1lYTnpkMjl5WkcwQUFBQVdlbVpxY25KcVpHdGlZMmswTW5ReVlYaDVaRFExWVd3QUFBQUJhQUp0QUFBQUMzUnlZV05sY0dGeVpXNTBiUUFBQURjd01DMDFNRGRoTUdSbE9HWm1NekpsWmpVMU9EaGlZV1psWkRZMk1XWXpaVFZrTlMxa1ptTTVZMkl3Wm1NeE5tRTBNbUU1TFRBeGFnPT1uBgCeY-eckgFiAAFRgA.5-aLUjF4RiPoYASwWYfSmWuTEc4cT0u8J9cyBUiP9BY","expires_at":1729813989,"flow_id":"eeb66205-5f53-4f64-acbc-deed47293f04","client_ice_credentials":{"username":"hgwh","password":"j2fqufatn7xlrrvv6fsvea"},"gateway_ice_credentials":{"username":"ejqt","password":"zfjrrjdkbci42t2axyd45a"}}}"#;

    #[test]
    fn can_deserialize_create_authorization() {
        let token = flow_tracker::TEST_INGEST_TOKEN;
        let json = CREATE_AUTHORIZATION.replace(
            r#""flow_id""#,
            &format!(r#""use_iceless":false,"flow_logs_ingest_token":"{token}","flow_id""#),
        );

        let message = serde_json::from_str::<IngressMessages>(&json).unwrap();

        let IngressMessages::CreateAuthorization(authorization) = message else {
            panic!("expected CreateAuthorization");
        };
        assert!(!authorization.use_frostlink);
        assert_eq!(authorization.flow_logs_ingest_token.as_str(), token);
    }

    #[test]
    fn portal_mode_create_authorization_gives_the_portal_secrets() {
        use crate::messages::PeerSecrets;

        let token = flow_tracker::TEST_INGEST_TOKEN;
        let json = CREATE_AUTHORIZATION.replace(
            r#""flow_id""#,
            &format!(r#""use_iceless":false,"flow_logs_ingest_token":"{token}","flow_id""#),
        );
        let IngressMessages::CreateAuthorization(authorization) =
            serde_json::from_str::<IngressMessages>(&json).unwrap()
        else {
            panic!("expected CreateAuthorization");
        };

        let PeerSecrets::Portal {
            preshared_key,
            local,
            remote,
        } = authorization.secrets
        else {
            panic!("expected portal secrets");
        };
        assert_eq!(
            preshared_key.expose_secret().to_string(),
            "BzPiNE9qszKczZcZzGsyieLYeJ2EQfkfdibls/l3beM="
        );
        assert_eq!(local.username, "ejqt");
        assert_eq!(remote.username, "hgwh");
    }

    #[test]
    fn device_mode_create_authorization_gives_the_client_key() {
        use crate::messages::PeerSecrets;

        let token = flow_tracker::TEST_INGEST_TOKEN;
        let json = serde_json::json!({
            "event": "create_authorization",
            "payload": {
                "ref": "signed-reference",
                "psk_mode": "device_v1",
                "client": {
                    "id": "3abd725a-733b-4801-ac16-72f26cd98a24",
                    "public_key": "fiAjSBWDgQfD1CFJkTwOf4zg+1QhH0eTT+oLaVIMpH8=",
                    "psk_public_key": "ew1H2TQn+DERYHgcfHM/2J+IlwrvSQ2KoO4ZpMuKGxQ=",
                    "ipv4": "100.93.74.51",
                    "ipv6": "fd00:2021:1111::f:853b"
                },
                "resource": {"id": "c7793628-8579-465b-83e3-1a5d4af4db3b", "name": "MyCorp Network", "type": "cidr", "address": "172.20.0.0/16", "filters": []},
                "expires_at": 1729813989,
                "use_iceless": false,
                "flow_logs_ingest_token": token
            }
        });
        let IngressMessages::CreateAuthorization(authorization) =
            serde_json::from_value::<IngressMessages>(json).unwrap()
        else {
            panic!("expected CreateAuthorization");
        };

        assert!(matches!(
            authorization.secrets,
            PeerSecrets::DeviceV1 { .. }
        ));
    }

    #[test]
    fn serialize_authorization_created_with_psk_public_key() {
        let message = EgressMessages::AuthorizationCreated {
            reference: "signed-reference".to_owned(),
            psk_public_key: Some(
                "ew1H2TQn+DERYHgcfHM/2J+IlwrvSQ2KoO4ZpMuKGxQ="
                    .parse()
                    .unwrap(),
            ),
        };

        assert_eq!(
            serde_json::to_value(&message).unwrap(),
            serde_json::json!({
                "event": "authorization_created",
                "payload": {
                    "ref": "signed-reference",
                    "psk_public_key": "ew1H2TQn+DERYHgcfHM/2J+IlwrvSQ2KoO4ZpMuKGxQ="
                }
            })
        );
    }

    #[test]
    fn create_authorization_picks_up_use_frostlink() {
        let token = flow_tracker::TEST_INGEST_TOKEN;
        let json = CREATE_AUTHORIZATION.replace(
            r#""flow_id""#,
            &format!(r#""use_iceless":true,"flow_logs_ingest_token":"{token}","flow_id""#),
        );

        let message = serde_json::from_str::<IngressMessages>(&json).unwrap();

        let IngressMessages::CreateAuthorization(authorization) = message else {
            panic!("expected CreateAuthorization");
        };
        assert!(authorization.use_frostlink);
    }

    #[test]
    fn create_authorization_requires_ingest_token() {
        let json = CREATE_AUTHORIZATION.replace(r#""flow_id""#, r#""use_iceless":false,"flow_id""#);

        serde_json::from_str::<IngressMessages>(&json).unwrap_err();
    }

    #[test]
    fn serialize_authorization_created() {
        let message = EgressMessages::AuthorizationCreated {
            reference: "signed-reference".to_owned(),
            psk_public_key: None,
        };
        let expected_json =
            r#"{"event":"authorization_created","payload":{"ref":"signed-reference"}}"#;

        assert_eq!(serde_json::to_string(&message).unwrap(), expected_json);
    }

    #[test]
    fn serialize_no_relays_message() {
        let message = EgressMessages::NoRelays {
            excluded_relay_ids: vec!["c5a1b2d3-0e8f-4a6b-9c7d-2e1f0a3b4c5d".parse().unwrap()],
        };
        let expected_json = r#"{"event":"no_relays","payload":{"excluded_relay_ids":["c5a1b2d3-0e8f-4a6b-9c7d-2e1f0a3b4c5d"]}}"#;
        let actual_json = serde_json::to_string(&message).unwrap();

        assert_eq!(actual_json, expected_json);
    }

    #[test]
    fn serialize_set_snownet_capabilities_message() {
        let message = EgressMessages::SetSnownetCapabilities(SnownetCapabilities::LOCAL);
        let expected_json = r#"{"event":"set_snownet_capabilities","payload":{"iceless":true}}"#;
        let actual_json = serde_json::to_string(&message).unwrap();

        assert_eq!(actual_json, expected_json);
    }

    #[test]
    fn faulty_candidate_get_skipped() {
        let bad_candidates = serde_json::json!({ "client_id": "f16ecfa0-a94f-4bfd-a2ef-1cc1f2ef3da3", "candidates": ["foo", "bar", "baz", "candidate:fffeff6435be70ddbf995982 1 udp 1694498559 87.121.72.60 57114 typ srflx raddr 0.0.0.0 rport 0"] });

        let client_candidates = ClientIceCandidates::deserialize(bad_candidates).unwrap();

        assert_eq!(client_candidates.candidates.len(), 1);
    }
}
