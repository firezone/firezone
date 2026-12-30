/// The gateway's allocator, so the benchmark exercises the same one.
#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

use std::time::Duration;

use criterion::Criterion;
use criterion::measurement::Measurement;
use tunnel_bench::measure::{Measure, StageCpu, Wall};

fn main() {
    // Record metrics like the binaries do, so their cost shows up in the results.
    otel_metrics_export::install_meter_provider(|builder| builder);

    let recorder = std::env::var_os("DIAL9_DIR").map(|dir| {
        let hz = std::env::var("DIAL9_HZ").map_or(0, |hz| hz.parse().unwrap());
        let sched = std::env::var_os("DIAL9_SCHED").is_some();

        profiling::install(dir.as_ref(), hz, sched).unwrap()
    });

    match Measure::from_env() {
        measure @ Measure::Wall => run(Wall, measure),
        measure @ Measure::Cpu(stage) => run(StageCpu(stage), measure),
    }

    if let Some(recorder) = recorder {
        recorder.graceful_shutdown(Duration::from_secs(120));
    }
}

fn run<M: Measurement + Copy>(measurement: M, measure: Measure) {
    let mut criterion = Criterion::default()
        .with_measurement(measurement)
        .warm_up_time(Duration::from_millis(500))
        .measurement_time(Duration::from_millis(1500))
        .without_plots()
        .configure_from_args();

    tunnel_bench::throughput::bench(&mut criterion, measurement, measure.name());
    criterion.final_summary();
}
