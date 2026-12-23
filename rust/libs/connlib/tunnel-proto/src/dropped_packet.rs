use std::net::SocketAddr;

use anyhow::ErrorExt as _;
use ip_packet::{IpNumber, IpPacket, Protocol};
use otel_instruments::{DropReason, DroppedPacket, Transport};

pub(crate) fn dropped_ip_packet(packet: &IpPacket, reason: DropReason) -> DroppedPacket {
    let transport = match packet.next_header() {
        IpNumber::TCP => Transport::Tcp,
        IpNumber::UDP => Transport::Udp,
        IpNumber::ICMP | IpNumber::ICMP_V6 => Transport::Icmp,
        _ => Transport::Other,
    };
    let ports = match (packet.source_protocol(), packet.destination_protocol()) {
        (Ok(Protocol::Tcp(src)), Ok(Protocol::Tcp(dst)))
        | (Ok(Protocol::Udp(src)), Ok(Protocol::Udp(dst))) => Some((src, dst)),
        _ => None,
    };

    DroppedPacket::new(
        transport,
        packet.source(),
        packet.destination(),
        ports,
        reason,
    )
}

pub(crate) fn undecapsulated_datagram(
    error: anyhow::Error,
    from: SocketAddr,
    local: SocketAddr,
    datagram: &[u8],
) -> anyhow::Error {
    let reason = if error.any_is::<snownet::UnknownConnection>() {
        DropReason::UnknownConnection
    } else {
        DropReason::DecapsulationFailed
    };

    error.context(DroppedPacket::udp_datagram(
        from,
        local,
        packet_kind::classify(datagram),
        reason,
    ))
}
