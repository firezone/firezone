use anyhow::ErrorExt as _;

/// Why a packet was dropped.
///
/// Recorded as the `error.type` of `connlib.network.dropped`.
#[derive(Debug, thiserror::Error, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    #[error("Not allowed")]
    NotAllowed,
    #[error("Expired NAT session")]
    ExpiredNatSession,
    #[error("Not a Firezone peer")]
    NotAPeer,
    #[error("No peer state")]
    NoPeerState,
    #[error("No connection")]
    NotConnected,
    #[error("OutboundIcmpError")]
    OutboundIcmpError,
    #[error("Packet source IP does not match TUN device")]
    NotTunnelSourceIp,
    #[error("Packet destination IP is TUN device")]
    PacketToSelf,
    #[error("Unknown resource")]
    UnknownResource,
    #[error("Routing loop")]
    RoutingLoop,
    #[error("Not a client IP")]
    NotClientIp,
    #[error("Unknown connection")]
    UnknownConnection,
    #[error("Failed to decapsulate")]
    DecapsulationFailed,
    #[error("Queue full")]
    QueueFull,
    #[error("Buffer full")]
    BufferFull,
    #[error("TUN write failed")]
    TunWriteFailed,
    #[error("Destination unreachable")]
    DestinationUnreachable,
    #[error("Unclassified")]
    Unclassified,
}

impl DropReason {
    /// The reason attached anywhere in `error`'s chain, or [`DropReason::Unclassified`].
    pub fn of(error: &anyhow::Error) -> Self {
        error
            .any_downcast_ref::<DropReason>()
            .copied()
            .unwrap_or(DropReason::Unclassified)
    }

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
            DropReason::DestinationUnreachable => "DestinationUnreachable",
            DropReason::Unclassified => "Unclassified",
        }
    }
}

impl From<DropReason> for opentelemetry::Value {
    fn from(value: DropReason) -> Self {
        opentelemetry::Value::from(value.as_str())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_tagged_reason() {
        let error = anyhow::anyhow!("boom").context(DropReason::NotAllowed);

        assert_eq!(DropReason::of(&error), DropReason::NotAllowed);
    }

    #[test]
    fn reads_reason_below_further_context() {
        let error = anyhow::anyhow!("boom")
            .context(DropReason::QueueFull)
            .context("Failed to handle packet");

        assert_eq!(DropReason::of(&error), DropReason::QueueFull);
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(DropReason::of(&error), DropReason::Unclassified);
    }
}
