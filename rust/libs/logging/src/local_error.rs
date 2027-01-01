use tracing::Metadata;

/// Logs on `ERROR` without reporting the event to Sentry.
///
/// Use it for problems that only the customer can fix, such as a full disk.
/// The target starts with the caller's module path, so log filters apply as usual.
#[macro_export]
macro_rules! local_error {
    ($($arg:tt)+) => {
        ::tracing::error!(target: ::std::concat!(::std::module_path!(), "::local_only"), $($arg)+)
    };
}

pub(crate) fn is_local(metadata: &Metadata<'_>) -> bool {
    metadata.target().ends_with("::local_only")
}

#[cfg(test)]
mod tests {
    use crate::{CapturingWriter, sentry_layer};
    use tracing_subscriber::{Layer as _, filter::EnvFilter, fmt, layer::SubscriberExt as _};

    #[test]
    fn is_logged_but_not_reported() {
        let capture = CapturingWriter::default();
        let subscriber = tracing_subscriber::registry().with(sentry_layer()).with(
            fmt::layer()
                .with_writer(capture.clone())
                .without_time()
                .with_ansi(false)
                .with_target(false)
                .with_filter(EnvFilter::new("logging=error")),
        );

        let events = sentry::test::with_captured_events(|| {
            tracing::subscriber::with_default(subscriber, || {
                local_error!(path = "/spool", "Disk is full");
                tracing::error!("Something broke");
            })
        });

        assert_eq!(
            capture.lines().lines().map(str::trim).collect::<Vec<_>>(),
            vec![
                r#"ERROR Disk is full path="/spool""#,
                "ERROR Something broke"
            ]
        );
        assert_eq!(
            events
                .into_iter()
                .map(|event| event.message)
                .collect::<Vec<_>>(),
            vec![Some("Something broke".to_owned())]
        );
    }
}
