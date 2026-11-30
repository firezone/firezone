//! Integration tests of the tracker with `flow-log-writer`: the tracker's
//! records, emitted as tracing events, must spool losslessly into reports.

#![allow(clippy::unwrap_used)]

use jiff::Timestamp;
use std::{
    net::{Ipv4Addr, SocketAddr},
    time::Duration,
};

use base64::Engine as _;
use connlib_model::{ClientId, ClientOrGatewayId, ResourceId};
use flow_tracker::{FlowClose, FlowContext, FlowProtocol, IngestToken, Record, Role, Tracker};
use ip_packet::IpPacket;
use tracing_subscriber::layer::SubscriberExt as _;

/// Guards the field contract between [`flow_tracker::emit`] and the writer's
/// layer: an emitted record must round-trip losslessly into a spooled report.
#[test]
fn emitted_records_spool_via_flow_log_writer_layer() {
    let authz_id = "11111111-1111-1111-1111-111111111111";
    let record = Record {
        ingest_token: test_token(authz_id, "responder"),
        protocol: FlowProtocol::Tcp,
        inner_src_ip: "100.64.0.1".parse().unwrap(),
        inner_src_port: 1234,
        inner_dst_ip: "10.0.0.5".parse().unwrap(),
        inner_dst_port: 443,
        domain: Some("download.httpbin".parse().unwrap()),
        outers: vec![
            FlowContext::new(
                "198.51.100.1:51820".parse::<SocketAddr>().unwrap(),
                "203.0.113.7:51820".parse().unwrap(),
                jiff::Timestamp::new(1_700_000_000, 500).unwrap(),
            ),
            FlowContext::new(
                None,
                "203.0.113.7:51820".parse().unwrap(),
                jiff::Timestamp::new(1_700_000_030, 0).unwrap(),
            ),
        ],
        flow_start: jiff::Timestamp::new(1_700_000_000, 500).unwrap(),
        close: Some(FlowClose {
            flow_end: jiff::Timestamp::new(1_700_000_060, 0).unwrap(),
            last_packet: jiff::Timestamp::new(1_700_000_059, 0).unwrap(),
            rx_packets: 10,
            tx_packets: 12,
            rx_bytes: 1024,
            tx_bytes: 2048,
        }),
    };

    let spool = SpoolObserver::new(authz_id);
    spool.observe(|| flow_tracker::emit(&record));

    let payload = spool.report(".end.json");

    assert_eq!(payload["protocol"], "tcp");
    assert_eq!(payload["inner_src_ip"], record.inner_src_ip.to_string());
    assert_eq!(payload["inner_src_port"], record.inner_src_port);
    assert_eq!(payload["inner_dst_ip"], record.inner_dst_ip.to_string());
    assert_eq!(payload["inner_dst_port"], record.inner_dst_port);
    assert_eq!(payload["domain"], "download.httpbin");
    assert_eq!(
        payload["outers"],
        serde_json::json!([
            {"src_ip": "198.51.100.1", "src_port": 51820, "dst_ip": "203.0.113.7", "dst_port": 51820, "path_activated_at": "2023-11-14T22:13:20.000000500Z"},
            {"dst_ip": "203.0.113.7", "dst_port": 51820, "path_activated_at": "2023-11-14T22:13:50Z"},
        ])
    );
    assert_eq!(payload["flow_start"], "2023-11-14T22:13:20.000000500Z");
    // Attribution rides the token, not the spooled record.
    assert!(payload.get("initiator_actor_id").is_none());

    let close = record.close.as_ref().unwrap();
    assert_eq!(payload["flow_end"], "2023-11-14T22:14:20Z");
    assert_eq!(payload["last_packet"], "2023-11-14T22:14:19Z");
    assert_eq!(payload["rx_packets"], close.rx_packets);
    assert_eq!(payload["tx_packets"], close.tx_packets);
    assert_eq!(payload["rx_bytes"], close.rx_bytes);
    assert_eq!(payload["tx_bytes"], close.tx_bytes);
}

/// Guards the field contract between the spooled reports and the portal's
/// ingest endpoint: every report shape the tracker can produce must conform
/// to the Portal-generated OpenAPI schema committed at the workspace root.
#[test]
fn spooled_reports_conform_to_the_committed_ingest_contract() {
    let openapi = serde_json::from_slice::<serde_json::Value>(include_bytes!(
        "../../../../../elixir/priv/static/openapi.json"
    ))
    .unwrap();
    let schema = openapi
        .pointer("/components/schemas/FlowLogIngestRecord")
        .expect("Portal OpenAPI spec contains the flow-log ingest contract");
    let validator = jsonschema::options()
        .should_validate_formats(true)
        .build(schema)
        .unwrap();

    let authz_id = "aaaaaaaa-1111-2222-3333-444444444444";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        // A completed flow to a DNS resource over a relay: exercises `domain`
        // and an outer path without a source.
        flow_tracker::emit(&Record {
            ingest_token: test_token(authz_id, "responder"),
            protocol: FlowProtocol::Udp,
            inner_src_ip: "100.64.0.1".parse().unwrap(),
            inner_src_port: 40_000,
            inner_dst_ip: "10.0.0.5".parse().unwrap(),
            inner_dst_port: 443,
            domain: Some("download.httpbin".parse().unwrap()),
            outers: vec![FlowContext::new(
                None,
                "203.0.113.7:51820".parse().unwrap(),
                jiff::Timestamp::new(1_700_000_000, 0).unwrap(),
            )],
            flow_start: jiff::Timestamp::new(1_700_000_000, 0).unwrap(),
            close: Some(FlowClose {
                flow_end: jiff::Timestamp::new(1_700_000_060, 0).unwrap(),
                last_packet: jiff::Timestamp::new(1_700_000_059, 500).unwrap(),
                rx_packets: 10,
                tx_packets: 12,
                rx_bytes: 1024,
                tx_bytes: 2048,
            }),
        });

        // A tracked flow that roams: an open and a close report, two outer paths.
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        drive_tx_from(
            &mut tracker,
            "203.0.113.7:52000",
            &tcp_packet(ack(), &[0; 10]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(3),
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(5));
    });

    // The manual close plus the driven flow's open and close reports; a
    // fourth report for the same input should fail loudly.
    let reports = spool.reports();
    assert_eq!(reports.len(), 3);

    for (path, payload) in reports {
        if let Err(error) = validator.validate(&payload) {
            panic!("{} violates the contract: {error}", path.display());
        }
    }
}

/// Drives the tracker as a Gateway would and asserts that both halves of the
/// flow's report end up in the spool.
#[test]
fn tracked_packets_spool_open_and_completed_reports() {
    let authz_id = "22222222-2222-2222-2222-222222222222";
    let token = test_token(authz_id, "responder");

    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker::<(ClientId, ResourceId)>();

    let client = ClientId::from_u128(1);
    let resource = ResourceId::from_u128(2);

    // The Gateway's socket and the Client's public endpoint.
    let local = "203.0.113.1:51820".parse::<SocketAddr>().unwrap();
    let remote = "198.51.100.1:45000".parse::<SocketAddr>().unwrap();

    let client_ip = "100.64.0.1".parse::<Ipv4Addr>().unwrap();
    let resource_ip = "10.0.0.5".parse::<Ipv4Addr>().unwrap();
    let request =
        ip_packet::make::udp_packet(client_ip, resource_ip, 1234, 5201, b"hello").unwrap();
    let reply = ip_packet::make::udp_packet(resource_ip, client_ip, 5201, 1234, b"world!").unwrap();

    spool.observe(|| {
        {
            let flow = tracker.begin_network_packet(local, remote, Timestamp::UNIX_EPOCH);
            flow_tracker::record_decrypted_packet(&request);
            flow_tracker::record_peer(client, Role::Responder);
            flow_tracker::record_resource(resource);
            flow_tracker::record_ingest_token(Some(&token));
            drop(flow);
        }

        {
            let flow = tracker.begin_tun_packet(&reply, Timestamp::UNIX_EPOCH);
            flow_tracker::record_peer(client, Role::Responder);
            flow_tracker::record_resource(resource);
            flow_tracker::record_transmit(Some(local), remote);
            drop(flow);
        }

        tracker.close_all(Timestamp::UNIX_EPOCH);
    });

    let open = spool.report(".start.json");
    assert_eq!(open["protocol"], "udp");
    assert_eq!(open["inner_src_ip"], "100.64.0.1");
    assert_eq!(open["inner_src_port"], 1234);
    assert_eq!(open["inner_dst_ip"], "10.0.0.5");
    assert_eq!(open["inner_dst_port"], 5201);
    assert_eq!(
        open["outers"],
        serde_json::json!([
            {"src_ip": "198.51.100.1", "src_port": 45000, "dst_ip": "203.0.113.1", "dst_port": 51820, "path_activated_at": "1970-01-01T00:00:00Z"}
        ])
    );
    assert!(open.get("flow_end").is_none());

    let completed = spool.report(".end.json");
    assert_eq!(completed["inner_src_ip"], "100.64.0.1");
    assert_eq!(completed["tx_packets"], 1);
    assert_eq!(completed["tx_bytes"], 5);
    assert_eq!(completed["rx_packets"], 1);
    assert_eq!(completed["rx_bytes"], 6);
}

#[test]
fn syn_retransmit_updates_flow_instead_of_splitting() {
    let authz_id = "33333333-3333-3333-3333-333333333333";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(1),
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(2));
    });

    let flows = spool.completed_flows();
    assert_eq!(
        packet_counts(&flows),
        vec![(2, 0)],
        "retransmitted SYN counts into the same flow"
    );
}

#[test]
fn syn_retransmit_after_syn_ack_updates_flow() {
    let authz_id = "44444444-4444-4444-4444-444444444444";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        drive_rx(
            &mut tracker,
            &tcp_return_packet(syn_ack(), &[]),
            Timestamp::UNIX_EPOCH + Duration::from_secs(1),
        );
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(2),
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(3));
    });

    let flows = spool.completed_flows();
    assert_eq!(
        packet_counts(&flows),
        vec![(2, 1)],
        "a SYN retransmitted because the SYN-ACK got lost counts into the same flow"
    );
}

#[test]
fn syn_after_established_connection_splits_flow() {
    let authz_id = "88888888-8888-8888-8888-888888888888";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        drive_rx(
            &mut tracker,
            &tcp_return_packet(syn_ack(), &[]),
            Timestamp::UNIX_EPOCH + Duration::from_secs(1),
        );
        drive_tx(
            &mut tracker,
            &tcp_packet(ack(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(2),
        );
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(3),
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(4));
    });

    let flows = spool.completed_flows();
    assert_eq!(
        packet_counts(&flows),
        vec![(1, 0), (2, 1)],
        "a SYN after the handshake completed reuses the tuple for a new connection"
    );
}

#[test]
fn context_change_stamps_the_path_activation_time() {
    let authz_id = "99999999-9999-9999-9999-999999999999";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        // A packet on the unchanged path keeps the original stamp.
        drive_tx(
            &mut tracker,
            &tcp_packet(ack(), &[0; 10]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(5),
        );
        drive_tx_from(
            &mut tracker,
            "203.0.113.7:52000",
            &tcp_packet(ack(), &[0; 10]),
            authz_id,
            Timestamp::UNIX_EPOCH + Duration::from_secs(9),
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(10));
    });

    let [flow]: [serde_json::Value; 1] = spool.completed_flows().try_into().unwrap();
    assert_eq!(
        flow["outers"],
        serde_json::json!([
            {"src_ip": "203.0.113.7", "src_port": 51820, "dst_ip": "198.51.100.1", "dst_port": 51820, "path_activated_at": "1970-01-01T00:00:00Z"},
            {"src_ip": "203.0.113.7", "src_port": 52000, "dst_ip": "198.51.100.1", "dst_port": 51820, "path_activated_at": "1970-01-01T00:00:09Z"},
        ])
    );
}

#[test]
fn context_change_past_the_cap_splits_flow() {
    let authz_id = "77777777-7777-7777-7777-777777777777";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        // The 17th distinct tuple does not fit the cap of 16 and splits the flow.
        for i in 0..17u16 {
            drive_tx_from(
                &mut tracker,
                &format!("203.0.113.7:{}", 51820 + i),
                &tcp_packet(ack(), &[0; 10]),
                authz_id,
                Timestamp::UNIX_EPOCH + Duration::from_secs(u64::from(i)),
            );
        }
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(30));
    });

    assert_eq!(
        packet_counts(&spool.completed_flows()),
        vec![(1, 0), (16, 0)],
        "the flow splits only once the context list is full"
    );
}

#[test]
fn bare_ack_does_not_create_flow() {
    let authz_id = "55555555-5555-5555-5555-555555555555";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(ack(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(1));
    });

    assert_eq!(packet_counts(&spool.completed_flows()), vec![]);
}

#[test]
fn data_packet_creates_flow_without_syn() {
    let authz_id = "66666666-6666-6666-6666-666666666666";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(ack(), &[0; 100]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );
        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(1));
    });

    assert_eq!(packet_counts(&spool.completed_flows()), vec![(1, 0)]);
}

#[test]
fn added_packets_count_towards_one_flow() {
    let authz_id = "77777777-7777-7777-7777-777777777777";
    let spool = SpoolObserver::new(authz_id);
    let mut tracker = enabled_tracker();

    spool.observe(|| {
        drive_tx(
            &mut tracker,
            &tcp_packet(syn(), &[]),
            authz_id,
            Timestamp::UNIX_EPOCH,
        );

        let mut flow = tracker.begin_network_packet(
            "198.51.100.1:51820".parse().unwrap(),
            "203.0.113.7:51820".parse().unwrap(),
            Timestamp::UNIX_EPOCH,
        );
        flow_tracker::record_decrypted_packet(&tcp_packet(ack(), &[0; 100]));
        flow_tracker::record_peer(ClientId::from_u128(1), Role::Responder);
        flow_tracker::record_ingest_token(Some(&test_token(authz_id, "responder")));
        flow.count_packet(&tcp_packet(ack(), &[0; 200]));
        flow.count_packet(&tcp_packet(ack(), &[0; 50]));
        drop(flow);

        tracker.close_all(Timestamp::UNIX_EPOCH + Duration::from_secs(1));
    });

    let flows = spool.completed_flows();
    assert_eq!(packet_counts(&flows), vec![(4, 0)]);
    assert_eq!(flows[0]["tx_bytes"], 350);
}

fn enabled_tracker<S>() -> Tracker<S> {
    let mut tracker = Tracker::default();
    tracker.set_enabled(true);

    tracker
}

/// Runs the initiator-to-responder packet through the tracker's public
/// entry points, as the gateway does for a packet arriving over the network.
fn drive_tx(
    tracker: &mut Tracker<ClientOrGatewayId>,
    packet: &IpPacket,
    authz_id: &str,
    now: Timestamp,
) {
    drive_tx_from(tracker, "203.0.113.7:51820", packet, authz_id, now);
}

/// [`drive_tx`] with the Client sending from `remote`, e.g. after a roam.
fn drive_tx_from(
    tracker: &mut Tracker<ClientOrGatewayId>,
    remote: &str,
    packet: &IpPacket,
    authz_id: &str,
    now: Timestamp,
) {
    let _flow = tracker.begin_network_packet(
        "198.51.100.1:51820".parse().unwrap(),
        remote.parse().unwrap(),
        now,
    );
    flow_tracker::record_decrypted_packet(packet);
    flow_tracker::record_peer(ClientId::from_u128(1), Role::Responder);
    flow_tracker::record_ingest_token(Some(&test_token(authz_id, "responder")));
}

/// Runs the responder-to-initiator return packet through the tracker's
/// public entry points, as the gateway does for a packet read from TUN.
fn drive_rx(tracker: &mut Tracker<ClientOrGatewayId>, packet: &IpPacket, now: Timestamp) {
    let _flow = tracker.begin_tun_packet(packet, now);
    flow_tracker::record_peer(ClientId::from_u128(1), Role::Responder);
    flow_tracker::record_transmit(
        Some("198.51.100.1:51820".parse().unwrap()),
        "203.0.113.7:51820".parse().unwrap(),
    );
}

fn syn() -> ip_packet::make::TcpFlags {
    ip_packet::make::TcpFlags {
        syn: true,
        ..Default::default()
    }
}

fn ack() -> ip_packet::make::TcpFlags {
    ip_packet::make::TcpFlags {
        ack: true,
        ..Default::default()
    }
}

fn syn_ack() -> ip_packet::make::TcpFlags {
    ip_packet::make::TcpFlags {
        syn: true,
        ack: true,
        ..Default::default()
    }
}

fn tcp_packet(flags: ip_packet::make::TcpFlags, payload: &[u8]) -> IpPacket {
    ip_packet::make::tcp_packet(
        "100.64.0.1".parse::<Ipv4Addr>().unwrap(),
        "10.0.0.5".parse::<Ipv4Addr>().unwrap(),
        1234,
        443,
        flags,
        payload,
    )
    .unwrap()
}

/// The matching return packet for [`tcp_packet`], in its natural
/// (responder-to-initiator) orientation.
fn tcp_return_packet(flags: ip_packet::make::TcpFlags, payload: &[u8]) -> IpPacket {
    ip_packet::make::tcp_packet(
        "10.0.0.5".parse::<Ipv4Addr>().unwrap(),
        "100.64.0.1".parse::<Ipv4Addr>().unwrap(),
        443,
        1234,
        flags,
        payload,
    )
    .unwrap()
}

/// Observes the tracker's only public output: the records it emits, spooled
/// to disk by `flow-log-writer`'s layer.
struct SpoolObserver {
    dir: tempfile::TempDir,
    authz_id: String,
}

impl SpoolObserver {
    fn new(authz_id: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        flow_log_writer::write_token(dir.path(), test_token(authz_id, "responder").as_str())
            .unwrap();

        Self {
            dir,
            authz_id: authz_id.to_owned(),
        }
    }

    fn observe(&self, f: impl FnOnce()) {
        let (layer, guard) = flow_log_writer::layer(self.dir.path().to_owned());
        let subscriber = tracing_subscriber::registry().with(layer);

        tracing::subscriber::with_default(subscriber, f);
        guard.join(); // every emitted report is on disk once this returns
    }

    fn completed_flows(&self) -> Vec<serde_json::Value> {
        let authz_dir = self.dir.path().join("responder").join(&self.authz_id);

        std::fs::read_dir(&authz_dir)
            .expect("spooled report dir exists")
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.to_string_lossy().ends_with(".end.json"))
            .map(|path| flow_log_spool::deserialize(&std::fs::read(path).unwrap()).unwrap())
            .collect()
    }

    /// Reads every report spooled for the authorization, paired with its path.
    fn reports(&self) -> Vec<(std::path::PathBuf, serde_json::Value)> {
        let authz_dir = self.dir.path().join("responder").join(&self.authz_id);

        std::fs::read_dir(&authz_dir)
            .expect("spooled report dir exists")
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.to_string_lossy().ends_with(".json"))
            .map(|path| {
                let payload = flow_log_spool::deserialize(&std::fs::read(&path).unwrap()).unwrap();

                (path, payload)
            })
            .collect()
    }

    /// Reads the payload of the only report whose name ends in `suffix`.
    fn report(&self, suffix: &str) -> serde_json::Value {
        let authz_dir = self.dir.path().join("responder").join(&self.authz_id);

        let report = std::fs::read_dir(&authz_dir)
            .expect("spooled report dir exists")
            .map(|entry| entry.unwrap().path())
            .find(|path| path.to_string_lossy().ends_with(suffix))
            .expect("report exists");

        flow_log_spool::deserialize(&std::fs::read(report).unwrap()).unwrap()
    }
}

/// The `(tx_packets, rx_packets)` of each completed flow, in stable order.
fn packet_counts(flows: &[serde_json::Value]) -> Vec<(u64, u64)> {
    let mut counts = flows
        .iter()
        .map(|flow| {
            (
                flow["tx_packets"].as_u64().unwrap(),
                flow["rx_packets"].as_u64().unwrap(),
            )
        })
        .collect::<Vec<_>>();
    counts.sort_unstable();

    counts
}

/// A JWT payload carrying every claim the portal guarantees on a token.
fn required_claims(policy_authorization_id: &str, role: &str) -> String {
    format!(
        r#"{{"account_id":"c1e296cd-b8ff-4565-8a4c-b6023a4a4b10","iat":1782756000,"exp":1785434400,"uploads_enabled":true,"role":"{role}","initiator_device_id":"d-1","responder_device_id":"d-2","policy_authorization_id":"{policy_authorization_id}","policy_id":"p-1","resource_id":"r-1","resource_name":"web","initiator_actor_id":"a-1","initiator_actor_name":"Alice","authorized_at":"2026-07-01T00:00:00Z","authorization_expires_at":"2026-07-02T00:00:00Z"}}"#
    )
}

/// Assembles and parses a well-formed ingest token for `authz_id`.
fn test_token(authz_id: &str, role: &str) -> IngestToken {
    let encode = |bytes: &[u8]| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes);

    let header = encode(br#"{"alg":"HS256"}"#);
    let payload = encode(required_claims(authz_id, role).as_bytes());
    let token = format!("{header}.{payload}.{}", encode(b"signature"));

    serde_json::from_value(serde_json::Value::String(token)).unwrap()
}
