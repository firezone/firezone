#![cfg_attr(test, allow(clippy::unwrap_used))]

//! Constructors for the OpenTelemetry attributes shared across Firezone's components.
//!
//! Attribute values must have a bounded set of possible values: they end up as
//! dimensions of a metric, so every distinct value creates a new time series.
//! Constructors here therefore collapse unbounded inputs (error messages,
//! unassigned protocol numbers) into placeholders or an `other` bucket.

use ip_packet::{IpPacket, IpVersion};
pub use opentelemetry::{KeyValue, Value};
use std::{io, net::SocketAddr};

#[macro_export]
macro_rules! service_name {
    () => {
        $crate::KeyValue::new("service.name", env!("CARGO_PKG_NAME"))
    };
}

#[macro_export]
macro_rules! service_version {
    () => {
        $crate::KeyValue::new("service.version", env!("CARGO_PKG_VERSION"))
    };
}

pub fn network_transport_udp() -> KeyValue {
    KeyValue::new("network.transport", "udp")
}

pub fn network_type_for_packet(p: &IpPacket) -> KeyValue {
    match p.version() {
        IpVersion::V4 => network_type_ipv4(),
        IpVersion::V6 => network_type_ipv6(),
    }
}

pub fn network_type_for_addr(addr: SocketAddr) -> KeyValue {
    match addr {
        SocketAddr::V4(_) => network_type_ipv4(),
        SocketAddr::V6(_) => network_type_ipv6(),
    }
}

pub fn network_type_ipv4() -> KeyValue {
    KeyValue::new("network.type", "ipv4")
}

pub fn network_type_ipv6() -> KeyValue {
    KeyValue::new("network.type", "ipv6")
}

pub fn network_io_direction_receive() -> KeyValue {
    KeyValue::new("network.io.direction", "receive")
}

pub fn network_io_direction_transmit() -> KeyValue {
    KeyValue::new("network.io.direction", "transmit")
}

/// The kind of socket a connection's path uses, e.g. `PeerToPeer` or `RelayToRelay`.
pub fn connection_socket(socket: &'static str) -> KeyValue {
    KeyValue::new("connection.socket", socket)
}

/// The agent a connection uses to select its network path, i.e. `ice` or `frostlink`.
pub fn connection_agent(agent: &'static str) -> KeyValue {
    KeyValue::new("connection.agent", agent)
}

/// The name of a thread, with the numbered `fz-crypto-{i}` threads collapsed into `fz-crypto`.
pub fn thread(name: &str) -> KeyValue {
    if name.starts_with("fz-crypto-") {
        return KeyValue::new("thread", "fz-crypto");
    }

    KeyValue::new("thread", name.to_owned())
}

pub fn stun_method(method: stun_codec::Method) -> KeyValue {
    use stun_codec::{
        rfc5389::methods::BINDING,
        rfc5766::methods::{ALLOCATE, CHANNEL_BIND, REFRESH},
    };

    let name = match method {
        BINDING => "binding",
        ALLOCATE => "allocate",
        REFRESH => "refresh",
        CHANNEL_BIND => "channel_bind",
        _ => "_OTHER",
    };

    KeyValue::new("stun.method", name)
}

pub fn io_error_code(e: &io::Error) -> Option<KeyValue> {
    Some(KeyValue::new("error.code", e.raw_os_error()? as i64))
}

pub fn io_error_type(e: &io::Error) -> KeyValue {
    error_type(format!("io::ErrorKind::{:?}", e.kind()))
}

pub fn error_type(value: impl Into<Value>) -> KeyValue {
    KeyValue::new("error.type", value)
}

/// The `error.type` of the first [`io::Error`] in the chain, or `_OTHER` if there is none.
pub fn first_io_error_as_error_type(error: &anyhow::Error) -> KeyValue {
    error
        .chain()
        .find_map(|e| e.downcast_ref::<io::Error>())
        .map(io_error_type)
        .unwrap_or_else(|| error_type("_OTHER"))
}

pub fn queue_item_ip_packet_batch() -> KeyValue {
    KeyValue::new("queue.item", "ip-packet-batch")
}

pub fn queue_item_gro_batch() -> KeyValue {
    KeyValue::new("queue.item", "udp-gro-batch")
}

pub fn queue_item_gso_batch() -> KeyValue {
    KeyValue::new("queue.item", "udp-gso-batch")
}

/// `relay.datapath = userspace`: relayed by the userspace TURN server.
pub fn relay_datapath_userspace() -> KeyValue {
    KeyValue::new("relay.datapath", "userspace")
}

/// `relay.datapath = xdp`: relayed by the in-kernel XDP program.
pub fn relay_datapath_xdp() -> KeyValue {
    KeyValue::new("relay.datapath", "xdp")
}

/// `relay.rate_limit.action = mark`: the packet was marked with ECN Congestion Experienced.
pub fn relay_rate_limit_action_mark() -> KeyValue {
    KeyValue::new("relay.rate_limit.action", "mark")
}

/// `relay.rate_limit.action = drop`: the packet was dropped.
pub fn relay_rate_limit_action_drop() -> KeyValue {
    KeyValue::new("relay.rate_limit.action", "drop")
}

/// Incoming OSI network-layer protocol for a raw IP version number.
pub fn network_type_for_ip_version(version: u8) -> KeyValue {
    match version {
        4 => network_type_ipv4(),
        6 => network_type_ipv6(),
        _ => KeyValue::new("network.type", "unknown"),
    }
}

/// Incoming IP ECN codepoint. `network.ecn` is a custom attribute, not an OTel standard.
pub fn network_ecn(ecn: u8) -> KeyValue {
    KeyValue::new(
        "network.ecn",
        match ecn {
            0 => "not_ect",
            1 => "ect1",
            2 => "ect0",
            3 => "ce",
            _ => "unknown",
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crypto_threads_collapse_into_one() {
        assert_eq!(thread("fz-crypto-3"), KeyValue::new("thread", "fz-crypto"));
        assert_eq!(
            thread("fz-eventloop"),
            KeyValue::new("thread", "fz-eventloop")
        );
    }

    #[test]
    fn io_error_type_serialisation() {
        let error = io::Error::from(io::ErrorKind::NetworkUnreachable);

        assert_eq!(
            io_error_type(&error),
            KeyValue::new("error.type", "io::ErrorKind::NetworkUnreachable")
        );
    }

    #[test]
    fn first_io_error_as_error_type_finds_wrapped_io_error() {
        let error = anyhow::Error::new(io::Error::from(io::ErrorKind::TimedOut)).context("Failed");

        assert_eq!(
            first_io_error_as_error_type(&error),
            KeyValue::new("error.type", "io::ErrorKind::TimedOut")
        );
        assert_eq!(
            first_io_error_as_error_type(&anyhow::anyhow!("1.2.3.4 is bad")),
            KeyValue::new("error.type", "_OTHER")
        );
    }

    #[test]
    fn maps_network_types() {
        for (version, expected) in [(4, "ipv4"), (6, "ipv6"), (0, "unknown")] {
            assert_eq!(
                network_type_for_ip_version(version),
                KeyValue::new("network.type", expected)
            );
        }
    }

    #[test]
    fn maps_ecn_codepoints() {
        for (ecn, expected) in [
            (0, "not_ect"),
            (1, "ect1"),
            (2, "ect0"),
            (3, "ce"),
            (4, "unknown"),
        ] {
            assert_eq!(network_ecn(ecn), KeyValue::new("network.ecn", expected));
        }
    }
}
