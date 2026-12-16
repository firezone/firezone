use std::{
    fmt::Display,
    net::{IpAddr, SocketAddr},
};

use ip_packet::{IpNumber, IpPacket, Protocol};

use crate::DropReason;
use otel_instruments::{Destination, DropError, Transport};

#[derive(Debug, thiserror::Error)]
#[error("Dropped packet: {error}")]
pub struct DroppedPacket {
    five_tuple: FiveTuple,
    error: DropReason,
}

impl DroppedPacket {
    pub fn not_allowed(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NotAllowed,
        }
    }

    pub fn expired_nat_session(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::ExpiredNatSession,
        }
    }

    pub fn not_a_peer(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NotAPeer,
        }
    }

    pub fn no_peer_state(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NoPeerState,
        }
    }

    pub fn not_connected(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NotConnected,
        }
    }

    pub fn outbound_icmp_error(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::OutboundIcmpError,
        }
    }

    pub fn not_tunnel_source_ip(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NotTunnelSourceIp,
        }
    }

    pub fn packet_to_self(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::PacketToSelf,
        }
    }

    pub fn unknown_resource(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::UnknownResource,
        }
    }

    pub fn unhandled_dns_sentinel(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::UnhandledDnsSentinel,
        }
    }

    pub fn malformed_dns_query(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::MalformedDnsQuery,
        }
    }

    pub fn not_client_ip(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NotClientIp,
        }
    }

    pub fn nat_table_full(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NatTableFull,
        }
    }

    pub fn nat_ports_exhausted(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::NatPortsExhausted,
        }
    }

    pub fn unknown_connection(local: SocketAddr, from: SocketAddr) -> Self {
        Self {
            five_tuple: FiveTuple::for_datagram(local, from),
            error: DropReason::UnknownConnection,
        }
    }

    pub fn decapsulation_failed(local: SocketAddr, from: SocketAddr) -> Self {
        Self {
            five_tuple: FiveTuple::for_datagram(local, from),
            error: DropReason::DecapsulationFailed,
        }
    }

    pub fn routing_loop(packet: &IpPacket) -> Self {
        Self {
            five_tuple: FiveTuple::for_packet(packet),
            error: DropReason::RoutingLoop,
        }
    }

    pub fn reason(&self) -> DropReason {
        self.error
    }

    pub fn source(&self) -> impl Display {
        self.five_tuple.src
    }

    pub fn destination(&self) -> impl Display {
        self.five_tuple.dst
    }

    pub fn proto(&self) -> impl Display {
        ip_packet::ip_protocol_name(self.five_tuple.proto).unwrap_or("unknown")
    }
}

impl DropError for DroppedPacket {
    fn drop_reason(&self) -> DropReason {
        self.error
    }

    fn destination(&self) -> Option<Destination> {
        let transport = match self.five_tuple.proto {
            IpNumber::TCP => Transport::Tcp,
            IpNumber::UDP => Transport::Udp,
            IpNumber::ICMP | IpNumber::ICMP_V6 => Transport::Icmp,
            _ => Transport::Other,
        };
        let port = match self.five_tuple.dst {
            IpOrSocket::Socket(socket) => Some(socket.port()),
            IpOrSocket::Ip(_) => None,
        };

        Some(Destination { transport, port })
    }
}

#[derive(Debug, derive_more::Display, Clone, Copy)]
enum IpOrSocket {
    #[display("{_0}")]
    Ip(IpAddr),
    #[display("{_0}")]
    Socket(SocketAddr),
}

#[derive(Debug, Clone, Copy)]
struct FiveTuple {
    src: IpOrSocket,
    dst: IpOrSocket,
    proto: IpNumber,
}

impl FiveTuple {
    fn for_datagram(local: SocketAddr, from: SocketAddr) -> Self {
        Self {
            src: IpOrSocket::Socket(from),
            dst: IpOrSocket::Socket(local),
            proto: IpNumber::UDP,
        }
    }

    fn for_packet(p: &IpPacket) -> Self {
        let src_ip = p.source();
        let dst_ip = p.destination();
        let src_proto = p.source_protocol();
        let dst_proto = p.destination_protocol();

        match (src_proto, dst_proto) {
            (Ok(Protocol::Tcp(src_port)), Ok(Protocol::Tcp(dst_port))) => Self {
                src: IpOrSocket::Socket(SocketAddr::new(src_ip, src_port)),
                dst: IpOrSocket::Socket(SocketAddr::new(dst_ip, dst_port)),
                proto: p.next_header(),
            },
            (Ok(Protocol::Udp(src_port)), Ok(Protocol::Udp(dst_port))) => Self {
                src: IpOrSocket::Socket(SocketAddr::new(src_ip, src_port)),
                dst: IpOrSocket::Socket(SocketAddr::new(dst_ip, dst_port)),
                proto: p.next_header(),
            },
            (Ok(Protocol::IcmpEcho(_)), Ok(Protocol::IcmpEcho(_))) => Self {
                src: IpOrSocket::Ip(src_ip),
                dst: IpOrSocket::Ip(dst_ip),
                proto: p.next_header(),
            },
            _ => Self {
                src: IpOrSocket::Ip(src_ip),
                dst: IpOrSocket::Ip(dst_ip),
                proto: p.next_header(),
            },
        }
    }
}
