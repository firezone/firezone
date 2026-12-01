use anyhow::ErrorExt as _;

/// Why a packet was dropped.
///
/// Attach it as context to the error of a dropped packet; [`DropReason::of`] reads it back.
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
    #[display("Unclassified")]
    Unclassified,
}

impl DropReason {
    /// The reason attached anywhere in `error`'s chain, or [`DropReason::Unclassified`].
    pub fn of(error: &anyhow::Error) -> Self {
        error
            .any_downcast_ref::<DropReason>()
            .copied()
            .or_else(|| {
                error
                    .any_downcast_ref::<crate::UnroutablePacket>()
                    .map(|e| e.reason())
            })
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
