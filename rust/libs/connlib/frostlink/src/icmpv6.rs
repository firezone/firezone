//! ICMPv6 echo over the WG envelope, using addresses in the
//! `100::/64` discard prefix (RFC 6666) so they can't leak.

use std::net::{IpAddr, Ipv6Addr};

use ip_packet::{Icmpv6Type, IpPacket};

pub const PROBE_SRC: Ipv6Addr = Ipv6Addr::new(0x0100, 0, 0, 0, 0, 0xdead, 0x01ce, 0x0001);
pub const PROBE_DST: Ipv6Addr = Ipv6Addr::new(0x0100, 0, 0, 0, 0, 0xdead, 0x01ce, 0x0002);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Echo {
    Request,
    Reply,
}

/// The echo reply payload with which a responder acknowledges a padded request, telling the sender
/// that it receives path MTU probes.
const MARKER: [u8; 1] = [0x01];

/// A path probe: an ICMPv6 echo request or reply between the magic probe addresses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Probe {
    pub(crate) kind: Echo,
    pub(crate) id: u16,
    pub(crate) seq: u16,
    /// A request carries padding; a reply carries the [`MARKER`].
    pub(crate) padded: bool,
}

impl Probe {
    /// Parses `packet` as a probe, if it is one.
    pub fn try_parse(packet: &IpPacket) -> Option<Self> {
        if packet.source() != IpAddr::V6(PROBE_SRC) || packet.destination() != IpAddr::V6(PROBE_DST)
        {
            return None;
        }

        let icmp = packet.as_icmpv6()?;
        #[expect(
            clippy::wildcard_enum_match_arm,
            reason = "We only want to match on these variants"
        )]
        let (kind, header) = match icmp.icmp_type() {
            Icmpv6Type::EchoRequest(h) => (Echo::Request, h),
            Icmpv6Type::EchoReply(h) => (Echo::Reply, h),
            _ => return None,
        };

        let padded = match kind {
            Echo::Request => !icmp.payload().is_empty(),
            Echo::Reply => icmp.payload() == MARKER,
        };

        Some(Self {
            kind,
            id: header.id,
            seq: header.seq,
            padded,
        })
    }
}

pub(crate) fn build_echo_request(id: u16, seq: u16) -> IpPacket {
    ip_packet::make::icmp_request_packet(IpAddr::V6(PROBE_SRC), IpAddr::V6(PROBE_DST), seq, id, &[])
        .expect("magic addresses and empty payload always fit")
}

/// Builds an echo request of `len` bytes in total.
pub(crate) fn build_padded_echo_request(id: u16, seq: u16, len: usize) -> IpPacket {
    ip_packet::make::icmpv6_echo_request_of_len(PROBE_SRC, PROBE_DST, seq, id, len)
        .expect("probe sizes are between the minimum and the maximum packet size")
}

/// Builds an echo reply, carrying the [`MARKER`] if the request was padded.
pub(crate) fn build_echo_reply(id: u16, seq: u16, padded: bool) -> IpPacket {
    let payload: &[u8] = if padded { &MARKER } else { &[] };

    ip_packet::make::icmp_reply_packet(
        IpAddr::V6(PROBE_SRC),
        IpAddr::V6(PROBE_DST),
        seq,
        id,
        payload,
    )
    .expect("magic addresses and marker always fit")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_echo_request() {
        let packet = build_echo_request(0x1234, 0x5678);
        let probe = Probe::try_parse(&packet).expect("parses");
        assert_eq!(probe.kind, Echo::Request);
        assert_eq!(probe.id, 0x1234);
        assert_eq!(probe.seq, 0x5678);
    }

    #[test]
    fn round_trip_echo_reply() {
        let packet = build_echo_reply(0x0001, 0xffff, false);
        let probe = Probe::try_parse(&packet).expect("parses");
        assert_eq!(probe.kind, Echo::Reply);
        assert_eq!(probe.id, 0x0001);
        assert_eq!(probe.seq, 0xffff);
    }

    #[test]
    fn padded_request_is_answered_with_marker() {
        let request = build_padded_echo_request(1, 2, ip_packet::MAX_RECV_IP_SIZE);
        assert_eq!(request.packet().len(), ip_packet::MAX_RECV_IP_SIZE);

        let request = Probe::try_parse(&request).expect("parses");
        assert!(request.padded);

        let reply = build_echo_reply(request.id, request.seq, request.padded);
        assert!(Probe::try_parse(&reply).expect("parses").padded);
    }

    #[test]
    fn unpadded_request_is_answered_without_marker() {
        let request = Probe::try_parse(&build_echo_request(1, 2)).expect("parses");
        assert!(!request.padded);

        let reply = build_echo_reply(request.id, request.seq, request.padded);
        assert!(!Probe::try_parse(&reply).expect("parses").padded);
    }

    #[test]
    fn parse_rejects_wrong_addresses() {
        let packet = ip_packet::make::icmp_request_packet(
            IpAddr::V6(Ipv6Addr::LOCALHOST),
            IpAddr::V6(PROBE_DST),
            0,
            0,
            &[],
        )
        .unwrap();
        assert!(Probe::try_parse(&packet).is_none());
    }

    #[test]
    fn parse_rejects_non_icmpv6() {
        let packet = ip_packet::make::udp_packet(PROBE_SRC, PROBE_DST, 1, 2, &[]).unwrap();
        assert!(Probe::try_parse(&packet).is_none());
    }

    #[test]
    fn id_and_seq_are_preserved_through_full_range() {
        for id in [0u16, 1, 0x7fff, 0x8000, 0xffff] {
            for seq in [0u16, 0xaa55, 0xffff] {
                let packet = build_echo_request(id, seq);
                let probe = Probe::try_parse(&packet).expect("parses");
                assert_eq!(probe.id, id, "id roundtrip");
                assert_eq!(probe.seq, seq, "seq roundtrip");
            }
        }
    }
}
