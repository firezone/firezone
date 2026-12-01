use anyhow::ErrorExt as _;

pub use otel_instruments::DropReason;

/// The reason attached anywhere in `error`'s chain, or [`DropReason::Unclassified`].
pub fn drop_reason_of(error: &anyhow::Error) -> DropReason {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_tagged_reason() {
        let error = anyhow::anyhow!("boom").context(DropReason::NotAllowed);

        assert_eq!(drop_reason_of(&error), DropReason::NotAllowed);
    }

    #[test]
    fn reads_reason_below_further_context() {
        let error = anyhow::anyhow!("boom")
            .context(DropReason::QueueFull)
            .context("Failed to handle packet");

        assert_eq!(drop_reason_of(&error), DropReason::QueueFull);
    }

    #[test]
    fn untagged_is_unclassified() {
        let error = anyhow::anyhow!("boom").context("Failed to handle packet");

        assert_eq!(drop_reason_of(&error), DropReason::Unclassified);
    }
}
