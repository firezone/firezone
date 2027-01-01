use std::future::Future;
use std::sync::Arc;

use anyhow::{Context as _, Result};
use tokio::sync::Mutex;

/// Runs disk writes on the blocking pool, one at a time.
///
/// A blocking write cannot be cancelled, so it keeps running when its future is dropped.
/// Further writes fail until it finishes, which keeps a stalled disk from piling up threads.
#[derive(Default)]
pub struct BlockingWriter {
    running: Arc<Mutex<()>>,
}

impl BlockingWriter {
    pub fn run<F>(&self, write: F) -> impl Future<Output = Result<()>> + use<F>
    where
        F: FnOnce() -> Result<()> + Send + 'static,
    {
        let running = self.running.clone();

        async move {
            let guard = running
                .try_lock_owned()
                .context("Previous write is still running")?;

            tokio::task::spawn_blocking(move || {
                let _guard = guard;

                write()
            })
            .await
            .context("Write task failed")??;

            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures::FutureExt as _;
    use std::sync::mpsc;

    #[tokio::test]
    async fn fails_while_an_abandoned_write_is_running() {
        let writer = BlockingWriter::default();
        let (_release, released) = mpsc::channel::<()>();
        let stalled = writer.run(move || {
            let _ = released.recv();

            Ok(())
        });
        assert!(stalled.now_or_never().is_none());

        let error = writer.run(|| Ok(())).await.unwrap_err();

        assert_eq!(error.to_string(), "Previous write is still running");
    }
}
