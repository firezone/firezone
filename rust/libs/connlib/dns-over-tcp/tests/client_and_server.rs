#![allow(clippy::unwrap_used)]
#![allow(clippy::print_stdout)]

use jiff::Timestamp;
use std::{
    collections::BTreeSet,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4},
    time::Duration,
};

use dns_over_tcp::QueryResult;
use dns_types::{Query, RecordType, ResponseBuilder, ResponseCode};

#[test]
fn smoke() {
    let _guard = logging::test(
        "netlink_proto=off,wire::dns::res=trace,dns_over_tcp=trace,smoltcp=trace,debug",
    );

    let ipv4 = Ipv4Addr::from([100, 90, 215, 97]);
    let ipv6 = Ipv6Addr::from([0xfd00, 0x2021, 0x1111, 0x0, 0x0, 0x0, 0x0016, 0x588f]);

    let resolver_addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(100, 100, 111, 1), 53));

    let mut dns_client = dns_over_tcp::Client::new(
        Timestamp::constant(1_700_000_000, 0),
        Duration::from_secs(10),
        [0u8; 32],
    );
    dns_client.set_source_interface(ipv4, ipv6);

    let mut dns_server = dns_over_tcp::Server::new(Timestamp::constant(1_700_000_000, 0));
    dns_server.set_listen_addresses::<1>(BTreeSet::from([resolver_addr]));

    for id in 0..5 {
        dns_client
            .send_query(
                resolver_addr,
                Query::new("example.com".parse().unwrap(), RecordType::A).with_id(id),
            )
            .unwrap();
    }

    let results = std::iter::from_fn(|| progress(&mut dns_client, &mut dns_server))
        .take(5)
        .collect::<Vec<_>>();

    for query_result in results {
        let result = query_result.result.unwrap();

        println!("{result:?}")
    }
}

#[test]
fn concurrent_queries_with_same_id() {
    let _guard = logging::test(
        "netlink_proto=off,wire::dns::res=trace,dns_over_tcp=trace,smoltcp=trace,debug",
    );

    let ipv4 = Ipv4Addr::from([100, 90, 215, 97]);
    let ipv6 = Ipv6Addr::from([0xfd00, 0x2021, 0x1111, 0x0, 0x0, 0x0, 0x0016, 0x588f]);

    let resolver_addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(100, 100, 111, 1), 53));

    let mut dns_client = dns_over_tcp::Client::new(
        Timestamp::constant(1_700_000_000, 0),
        Duration::from_secs(10),
        [0u8; 32],
    );
    dns_client.set_source_interface(ipv4, ipv6);

    let mut dns_server = dns_over_tcp::Server::new(Timestamp::constant(1_700_000_000, 0));
    dns_server.set_listen_addresses::<1>(BTreeSet::from([resolver_addr]));

    // Windows' stub resolver always uses query ID 1 for queries over TCP.
    for domain in ["foo.example.com", "bar.example.com"] {
        dns_client
            .send_query(
                resolver_addr,
                Query::new(domain.parse().unwrap(), RecordType::A).with_id(1),
            )
            .unwrap();
    }

    let results = std::iter::from_fn(|| progress(&mut dns_client, &mut dns_server))
        .take(2)
        .collect::<Vec<_>>();

    // Both concurrent queries must complete despite sharing wire ID 1 from the stub resolver.
    assert_eq!(results.len(), 2);
    assert_ne!(
        results[0].query.domain(),
        results[1].query.domain(),
        "the two same-ID queries must be de-multiplexed to their distinct domains"
    );
    assert_ne!(
        results[0].token, results[1].token,
        "the two same-ID queries must have distinct tokens"
    );

    for query_result in &results {
        let response = query_result.result.as_ref().unwrap();

        // The response is translated back to the original stub query ID.
        assert_eq!(response.id(), 1);
        assert_eq!(response.domain(), query_result.query.domain());
    }
}

#[test]
fn no_panic_after_set_listen_address() {
    let _guard = logging::test(
        "netlink_proto=off,wire::dns::res=trace,dns_over_tcp=trace,smoltcp=trace,debug",
    );

    let ipv4 = Ipv4Addr::from([100, 90, 215, 97]);
    let ipv6 = Ipv6Addr::from([0xfd00, 0x2021, 0x1111, 0x0, 0x0, 0x0, 0x0016, 0x588f]);

    let resolver_addr1 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(100, 100, 111, 1), 53));
    let resolver_addr2 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(100, 100, 111, 2), 53));
    let resolver_addr3 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::new(100, 100, 111, 3), 53));

    let mut dns_client = dns_over_tcp::Client::new(
        Timestamp::constant(1_700_000_000, 0),
        Duration::from_secs(10),
        [0u8; 32],
    );
    dns_client.set_source_interface(ipv4, ipv6);

    let mut dns_server = dns_over_tcp::Server::new(Timestamp::constant(1_700_000_000, 0));
    dns_server.set_listen_addresses::<2>(BTreeSet::from([resolver_addr1, resolver_addr2]));

    // Feed some queries.
    dns_client
        .send_query(
            resolver_addr1,
            Query::new("foo.example.com".parse().unwrap(), RecordType::A),
        )
        .unwrap();
    dns_client
        .send_query(
            resolver_addr2,
            Query::new("bar.example.com".parse().unwrap(), RecordType::A),
        )
        .unwrap();

    // Send all packets to server.
    let queries = receive_queries::<2>(&mut dns_client, &mut dns_server);

    // Change listen addresses
    dns_server.set_listen_addresses::<1>(BTreeSet::from([resolver_addr3]));

    for query in queries {
        let _ = dns_server.send_message(
            query.local,
            query.remote,
            ResponseBuilder::for_query(&query.message, ResponseCode::NXDOMAIN).build(),
        );
    }
}

fn receive_queries<const N: usize>(
    dns_client: &mut dns_over_tcp::Client,
    dns_server: &mut dns_over_tcp::Server,
) -> Vec<dns_over_tcp::Query> {
    let mut queries = Vec::with_capacity(N);

    loop {
        if let Some(packet) = dns_client.poll_outbound() {
            dns_server.handle_inbound(packet);
            continue;
        }

        if let Some(packet) = dns_server.poll_outbound() {
            dns_client.handle_inbound(packet);
            continue;
        }

        if let Some(query) = dns_server.poll_queries() {
            queries.push(query);
            continue;
        }

        dns_client.handle_timeout(Timestamp::constant(1_700_000_000, 0));
        dns_server.handle_timeout(Timestamp::constant(1_700_000_000, 0));

        if queries.len() == N {
            return queries;
        }
    }
}

fn progress(
    dns_client: &mut dns_over_tcp::Client,
    dns_server: &mut dns_over_tcp::Server,
) -> Option<QueryResult> {
    loop {
        if let Some(packet) = dns_client.poll_outbound() {
            if dns_server.accepts(&packet) {
                dns_server.handle_inbound(packet);
            }
            continue;
        }

        if let Some(packet) = dns_server.poll_outbound() {
            if dns_client.accepts(&packet) {
                dns_client.handle_inbound(packet);
            }
            continue;
        }

        if let Some(query) = dns_server.poll_queries() {
            dns_server
                .send_message(
                    query.local,
                    query.remote,
                    ResponseBuilder::for_query(&query.message, ResponseCode::NXDOMAIN).build(),
                )
                .unwrap();
            continue;
        }

        if let Some(query) = dns_client.poll_query_result() {
            return Some(query);
        }

        dns_client.handle_timeout(Timestamp::constant(1_700_000_000, 0));
        dns_server.handle_timeout(Timestamp::constant(1_700_000_000, 0));
    }
}
