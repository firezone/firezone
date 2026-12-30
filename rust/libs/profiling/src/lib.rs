//! Records what connlib's threads do into a [dial9](https://github.com/dial9-rs/dial9) trace.
//!
//! Everything here is a no-op unless [`install`] ran first.

use std::{io, path::Path, time::Duration};

use dial9::{
    Dial9Handle, Dial9HandleTokioExt as _, DiskBuffer, Recorder, RecorderPerfExt as _,
    TokioAttachOptions, TokioHooks,
    core::{ThreadTrackingGuard, clock_monotonic_ns},
    cpu::{CpuProfilingConfig, SchedEventConfig},
    format::TraceEvent,
};
pub use dial9::{block_on, spawn_in};
use tokio::runtime::{Builder, Runtime};

/// Starts recording to `dir`, until the returned [`Recorder`] is shut down.
pub fn install(dir: &Path, sample_hz: u64, sched: bool) -> io::Result<Recorder> {
    let writer = DiskBuffer::builder()
        .base_path(dir)
        .max_file_size(256 * 1024 * 1024)
        .max_total_size(2 * 1024 * 1024 * 1024)
        .rotation_period(Duration::from_secs(600))
        .build()?;
    let mut builder = dial9::recorder(writer);
    if sample_hz > 0 {
        builder = builder.with_cpu_profiling(
            CpuProfilingConfig::default()
                .frequency_hz(sample_hz)
                .include_kernel(true),
        );
    }
    if sched {
        builder = builder.with_sched_events(SchedEventConfig::default().include_kernel(true));
    }
    let recorder = builder.build();
    recorder
        .install_global_handle()
        .map_err(|e| io::Error::other(e.to_string()))?;

    Ok(recorder)
}

/// Builds a current-thread runtime whose polls, wakes and parks are recorded under `name`.
pub fn current_thread_runtime(
    name: &str,
    on_park: impl Fn() + Send + Sync + 'static,
) -> io::Result<Runtime> {
    let mut builder = Builder::new_current_thread();
    builder.enable_all();

    let mut hooks = TokioHooks::default();
    hooks.on_thread_park(on_park);

    Dial9Handle::current().attach_tokio_runtime(
        builder,
        TokioAttachOptions::builder()
            .runtime_name(name)
            .task_tracking_enabled(true)
            .tokio_hooks(hooks)
            .build(),
    )
}

/// Samples the calling thread, which is not driven by a runtime, until the guard is dropped.
pub fn track_current_thread() -> Option<ThreadTrackingGuard> {
    Dial9Handle::current().track_current_thread().ok()
}

pub fn now() -> u64 {
    clock_monotonic_ns()
}

/// A job run by a crypto worker.
#[derive(TraceEvent)]
pub struct CryptoJob {
    #[traceevent(timestamp)]
    pub end_ns: u64,
    #[traceevent(role = "span.duration", unit = "ns")]
    pub duration_ns: u64,
    /// How long the job waited for its worker.
    #[traceevent(unit = "ns")]
    pub queued_ns: u64,
    pub worker: u64,
    pub encrypt: bool,
}

/// The event loop taking the result of a decrypt job.
#[derive(TraceEvent)]
pub struct JobCollected {
    #[traceevent(timestamp)]
    pub at_ns: u64,
    /// How long the result waited after decryption, e.g. for the jobs before it.
    #[traceevent(unit = "ns")]
    pub waited_ns: u64,
}

pub fn record(event: impl TraceEvent + 'static) {
    dial9::record_event(event);
}
