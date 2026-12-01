/// Why a packet was dropped.
///
/// Recorded as the `error.type` of `connlib.network.dropped`.
#[derive(Debug, derive_more::Display, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    #[display("Not allowed")]
    NotAllowed,
    #[display("Expired NAT session")]
    ExpiredNatSession,
    #[display("Not a Firezone peer")]
    NotAPeer,
    #[display("No peer state")]
    NoPeerState,
    #[display("No connection")]
    NotConnected,
    #[display("OutboundIcmpError")]
    OutboundIcmpError,
    #[display("Packet source IP does not match TUN device")]
    NotTunnelSourceIp,
    #[display("Packet destination IP is TUN device")]
    PacketToSelf,
    #[display("Unknown resource")]
    UnknownResource,
    #[display("Routing loop")]
    RoutingLoop,
    #[display("Not a client IP")]
    NotClientIp,
    #[display("Unknown connection")]
    UnknownConnection,
    #[display("Failed to decapsulate")]
    DecapsulationFailed,
    #[display("Queue full")]
    QueueFull,
    #[display("Buffer full")]
    BufferFull,
    #[display("TUN write failed")]
    TunWriteFailed,
    #[display("Unclassified")]
    Unclassified,
}

impl DropReason {
    pub fn as_str(&self) -> &'static str {
        match self {
            DropReason::NotAllowed => "NotAllowed",
            DropReason::ExpiredNatSession => "ExpiredNatSession",
            DropReason::NotAPeer => "NotAPeer",
            DropReason::NoPeerState => "NoPeerState",
            DropReason::NotConnected => "NotConnected",
            DropReason::OutboundIcmpError => "OutboundIcmpError",
            DropReason::NotTunnelSourceIp => "NotTunnelSourceIp",
            DropReason::PacketToSelf => "PacketToSelf",
            DropReason::UnknownResource => "UnknownResource",
            DropReason::RoutingLoop => "RoutingLoop",
            DropReason::NotClientIp => "NotClientIp",
            DropReason::UnknownConnection => "UnknownConnection",
            DropReason::DecapsulationFailed => "DecapsulationFailed",
            DropReason::QueueFull => "QueueFull",
            DropReason::BufferFull => "BufferFull",
            DropReason::TunWriteFailed => "TunWriteFailed",
            DropReason::Unclassified => "Unclassified",
        }
    }
}

impl std::error::Error for DropReason {}

impl From<DropReason> for opentelemetry::Value {
    fn from(value: DropReason) -> Self {
        opentelemetry::Value::from(value.as_str())
    }
}
