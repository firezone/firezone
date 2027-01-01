use ip_packet::{IpPacket, IpVersion};

pub(crate) fn ip_version(packet: &IpPacket) -> otel_instruments::IpVersion {
    match packet.version() {
        IpVersion::V4 => otel_instruments::IpVersion::V4,
        IpVersion::V6 => otel_instruments::IpVersion::V6,
    }
}
