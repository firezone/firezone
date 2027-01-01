//! Centralised definitions of the OpenTelemetry instruments recorded throughout Firezone's Rust components.
//!
//! An instrument is identified by its name, kind and unit.
//! All call sites recording to the same instrument must use a single, consistent definition.
//! Individual data points are differentiated through attributes instead.

mod dropped_packets;
mod flow_handshakes;
mod memory_sampler;
mod packet_count;

pub use dropped_packets::{
    Direction, DropReason, DroppedPacket, DroppedPackets, Interface, Transport,
};
pub use flow_handshakes::FlowHandshakes;
pub use memory_sampler::MemorySampler;
pub use opentelemetry::metrics::{Counter, Gauge, Histogram, Meter, UpDownCounter};
pub use packet_count::{IpVersion, TunPacketCounts, UdpPacketCounts};

use opentelemetry::KeyValue;
use std::fmt;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

/// How many packets we have transferred.
pub fn network_packet_count() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.network.packet.count")
        .with_description("The number of packets transferred.")
        .with_unit("{packet}")
        .build()
}

/// How many IO errors we have encountered.
pub fn network_errors() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.network.errors")
        .with_description("Number of IO errors encountered")
        .with_unit("{error}")
        .build()
}

/// How many times a network write was retried after a transient queue-full error.
///
/// Shared across IO paths (UDP sockets, the TUN device); distinguish them via attributes.
pub fn network_retries() -> Histogram<u64> {
    connlib_meter()
        .u64_histogram("connlib.network.retries")
        .with_description(
            "How many times a network write was retried (spun) after a transient queue-full error before it succeeded or was dropped.",
        )
        .with_unit("{retry}")
        .with_boundaries((1..=24_u64).map(|i| i as f64).collect())
        .build()
}

/// Records how long a UDP send waits for socket capacity before making progress or failing.
pub fn network_send_blocked_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.network.send.blocked.duration")
        .with_description("Time from a blocked UDP send until progress or terminal failure.")
        .with_unit("s")
        .with_boundaries(vec![
            0.000_005, 0.000_010, 0.000_025, 0.000_050, 0.000_100, 0.000_250, 0.000_500, 0.001,
            0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0,
        ])
        .build()
}

/// How many packets we have processed in a single syscall.
///
/// The batch is the syscall: one packet per record means the IO path is not batching at all.
pub fn network_packet_batch_count() -> Histogram<u64> {
    connlib_meter()
        .u64_histogram("connlib.network.packet.batch_count")
        .with_description("How many packets we have processed in a single syscall.")
        .with_unit("{packet}")
        // Small batches are by far the most common, so keep unit steps over the range a single
        // GRO list can produce, coarsen through the mid range and fall back to a doubling ladder
        // for the tail. The top is the largest batch our IO paths produce: a Linux `recvmmsg`
        // fills up to 32 buffers, each holding a full GRO list of 64 datagrams.
        .with_boundaries(
            (1..=16_u64)
                .chain((20..=32).step_by(4))
                .chain([48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048])
                .map(|i| i as f64)
                .collect(),
        )
        .build()
}

/// How long a connected flow socket lived, from its creation until it left the socket pool.
///
/// Only recorded on Apple, the only platform with per-destination flow sockets. Sockets
/// displaced to make room for another pair carry `error.type=evicted`; those discarded with
/// the whole pool (e.g. rebinding on a network change) carry none.
pub fn flow_socket_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.flow_socket.duration")
        .with_description("How long a connected flow socket lived, by the reason it was removed.")
        .with_unit("s")
        .with_boundaries(vec![
            0.1, 0.5, 1.0, 5.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1_800.0, 3_600.0, 10_800.0,
            21_600.0, 43_200.0, 86_400.0,
        ])
        .build()
}

/// For how long the session has been running, split into time awake and asleep, to turn counts of rare events into rates per device-hour.
pub struct Uptime {
    counter: Counter<u64>,
    counted_until: jiff::Timestamp,
    asleep: Duration,
}

impl Uptime {
    pub fn new(now: jiff::Timestamp) -> Self {
        Self {
            counter: connlib_meter()
                .u64_counter("connlib.uptime")
                .with_description(
                    "For how long the session has been running, by whether the system was awake or asleep.",
                )
                .with_unit("s")
                .build(),
            counted_until: now,
            asleep: Duration::ZERO,
        }
    }

    /// Adds the whole seconds since the last call, counting `late_by` as asleep.
    pub fn record(&mut self, now: jiff::Timestamp, late_by: Duration) {
        let (awake, asleep) = self.advance(now, late_by);

        self.counter
            .add(awake, &[KeyValue::new("connlib.uptime.state", "awake")]);
        self.counter
            .add(asleep, &[KeyValue::new("connlib.uptime.state", "asleep")]);
    }

    /// Returns the whole seconds awake and asleep not yet counted.
    fn advance(&mut self, now: jiff::Timestamp, late_by: Duration) -> (u64, u64) {
        let total = now.duration_since(self.counted_until).as_secs().max(0) as u64;
        self.counted_until += jiff::SignedDuration::from_secs(total as i64);

        self.asleep += late_by;
        let asleep = self.asleep.as_secs().min(total);
        self.asleep -= Duration::from_secs(asleep);

        (total - asleep, asleep)
    }
}

/// Duration of a request to a relay, from its first transmission until its response.
pub fn relay_request_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.relay.request.duration")
        .with_description(
            "Duration of a request to a relay, from its first transmission until its response.",
        )
        .with_unit("s")
        .with_boundaries(vec![
            0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.15, 0.2, 0.3, 0.5, 1.0, 2.5,
            5.0, 10.0,
        ])
        .build()
}

/// How long a relay allocation lasted, from its first request until it is freed.
pub fn relay_allocation_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.relay.allocation.duration")
        .with_description("How long a relay allocation lasted, by the reason it was freed.")
        .with_unit("s")
        .with_boundaries(vec![
            1.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1_800.0, 3_600.0, 10_800.0, 21_600.0, 43_200.0,
            86_400.0, 604_800.0,
        ])
        .build()
}

/// Number of successful connections to the portal.
pub fn portal_connects() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.portal.connect")
        .with_description("Number of successful connections to the portal.")
        .with_unit("{connection}")
        .build()
}

/// Number of attempts to connect to the portal that failed, by cause.
pub fn portal_connect_failures() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.portal.connect.failure")
        .with_description("Number of attempts to connect to the portal that failed, by cause.")
        .with_unit("{failure}")
        .build()
}

/// How long a portal connection lasted, recorded when it ends.
pub fn portal_connection_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.portal.connection.duration")
        .with_description("How long a portal connection lasted, by the reason it ended.")
        .with_unit("s")
        .with_boundaries(vec![
            1.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1_800.0, 3_600.0, 10_800.0, 21_600.0, 43_200.0,
            86_400.0, 604_800.0,
        ])
        .build()
}

/// Number of connections by the network path in use, sampled periodically to show its distribution across devices.
pub fn connection_count() -> Histogram<u64> {
    connlib_meter()
        .u64_histogram("connlib.connection.count")
        .with_description("Number of connections by the network path in use.")
        .with_unit("{connection}")
        .with_boundaries(vec![
            0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 8.0, 10.0, 12.0, 16.0, 24.0, 32.0, 64.0, 128.0,
            256.0, 512.0, 1024.0,
        ])
        .build()
}

/// How often a remote address became contested by several Frostlink connections.
pub fn contested_addresses() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.address.contested")
        .with_description(
            "Number of remote addresses that several Frostlink connections validated a path to.",
        )
        .with_unit("{address}")
        .build()
}

/// How often we reset our network state, by `connlib.network.reset.reason`.
pub fn network_resets() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.network.resets")
        .with_description("Number of times we reset our network state, by reason.")
        .with_unit("{reset}")
        .build()
}

/// How long a URO-enabled UDP socket took from opting into URO until its first coalesced receive, by whether that receive proved coalescing broken.
pub fn uro_first_coalesced_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.socket.uro.first_coalesced.duration")
        .with_description(
            "Time from opting a UDP socket into URO until its first coalesced receive.",
        )
        .with_unit("s")
        .with_boundaries(vec![
            0.1, 0.5, 1.0, 5.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1_800.0, 3_600.0, 10_800.0,
            43_200.0, 86_400.0,
        ])
        .build()
}

/// Why we reset our network state.
///
/// Recorded as the `connlib.network.reset.reason` of `connlib.network.resets`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, strum::IntoStaticStr)]
#[strum(serialize_all = "snake_case")]
pub enum ResetReason {
    NetworkChanged,
    RequestedByUser,
    /// The event loop ran so late that the system was likely asleep without telling us.
    EventLoopLate {
        late_by: Duration,
    },
    /// A relay reported our public socket as taken by another device.
    SocketTaken,
}

impl fmt::Display for ResetReason {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NetworkChanged => write!(f, "network changed"),
            Self::RequestedByUser => write!(f, "requested by user"),
            Self::EventLoopLate { late_by } => write!(f, "event loop ran {late_by:.0?} late"),
            Self::SocketTaken => write!(f, "socket is taken by another device"),
        }
    }
}

impl From<ResetReason> for opentelemetry::Value {
    fn from(value: ResetReason) -> Self {
        opentelemetry::Value::from(<&'static str>::from(value))
    }
}

/// How long a connection took to establish or fail, from its creation until it can send packets or fails.
pub fn connection_setup_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.connection.setup.duration")
        .with_description("Time from creating a connection until it is established or fails.")
        .with_unit("s")
        .with_boundaries(vec![
            0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0, 30.0, 60.0,
        ])
        .build()
}

/// How long an established connection lasted, from its first completed WireGuard handshake until it ends.
pub fn connection_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.connection.duration")
        .with_description("How long an established connection lasted, by the reason it ended.")
        .with_unit("s")
        .with_boundaries(vec![
            1.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1_800.0, 3_600.0, 10_800.0, 21_600.0, 43_200.0,
            86_400.0,
        ])
        .build()
}

/// Measures how long connlib takes to recursively resolve a DNS query against an upstream resolver.
pub fn dns_lookup_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("dns.lookup.duration")
        .with_description("Duration of a recursive DNS lookup against an upstream resolver.")
        .with_unit("s")
        .with_boundaries(vec![
            0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0,
        ])
        .build()
}

/// Time between two answers the DNS cache served for the same name and type, as a fraction of the entry's TTL.
///
/// A re-query burst suggests that whatever answer we sent back to the caller was not accepted.
pub fn dns_cache_requery_interval() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.dns.cache.requery.interval")
        .with_description("Time since a cached answer was last served, as a fraction of its TTL.")
        .with_unit("1")
        .with_boundaries(vec![
            0.00001, 0.0001, 0.001, 0.01, 0.05, 0.1, 0.25, 0.5, 0.75, 1.0,
        ])
        .build()
}

pub fn dns_resource_record_age() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.dns.resource.record.age")
        .with_description("Age of the DNS Resource record used to answer a query locally.")
        .with_unit("s")
        .with_boundaries(vec![
            0.0, 1.0, 10.0, 60.0, 300.0, 1800.0, 3600.0, 21600.0, 86400.0, 604800.0,
        ])
        .build()
}

pub fn dns_resource_record_count() -> Histogram<u64> {
    connlib_meter()
        .u64_histogram("connlib.dns.resource.record.count")
        .with_description(
            "Number of records the matched DNS Resource has produced, recorded each time it answers a query locally.",
        )
        .with_unit("{record}")
        .with_boundaries(vec![
            1.0, 2.0, 5.0, 10.0, 25.0, 50.0, 100.0, 250.0, 500.0, 1000.0, 2500.0, 5000.0,
            10000.0, 25000.0, 50000.0, 100000.0, 250000.0, 500000.0, 1000000.0,
        ])
        .build()
}

/// Duration of exporting a batch of metrics to the portal, one record per attempt.
pub fn metrics_export_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("otel.sdk.exporter.operation.duration")
        .with_description("The duration of exporting a batch of telemetry records.")
        .with_unit("s")
        .with_boundaries(vec![
            0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0,
        ])
        .build()
}

/// Memory of the process that the platform enforces limits on, sampled periodically to show its distribution and peaks.
///
/// That is the resident set on Linux and Android, the physical footprint on Apple platforms and the private bytes on Windows.
///
/// The semantic conventions define `process.memory.usage` as an up-down counter, hence the different name.
fn process_memory_usage() -> Histogram<u64> {
    connlib_meter()
        .u64_histogram("connlib.process.memory.usage")
        .with_description("The amount of memory in use.")
        .with_unit("By")
        .with_boundaries(
            [
                8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 512,
            ]
            .map(|mib| f64::from(mib) * 1024.0 * 1024.0)
            .to_vec(),
        )
        .build()
}

/// Records how many items a queue already held when another one was enqueued.
///
/// Recorded by the producer, for one in every [`QueueDepth::SAMPLE_EVERY`] items.
pub struct QueueDepth<const N: usize> {
    histogram: Histogram<u64>,
    attributes: [KeyValue; N],
    enqueued: AtomicU32,
}

impl<const N: usize> QueueDepth<N> {
    const SAMPLE_EVERY: u32 = 32;

    pub fn new(attributes: [KeyValue; N]) -> Self {
        let histogram = connlib_meter()
            .u64_histogram("connlib.queue.depth")
            .with_description("How many items were already queued when an item was enqueued.")
            .with_unit("{item}")
            .with_boundaries(
                (0..10_u32)
                    .step_by(2)
                    .chain((10..=100).step_by(10))
                    .map(f64::from)
                    .collect(),
            )
            .build();

        Self {
            histogram,
            attributes,
            enqueued: AtomicU32::new(0),
        }
    }

    pub fn record(&self, depth: usize) {
        if !self
            .enqueued
            .fetch_add(1, Ordering::Relaxed)
            .is_multiple_of(Self::SAMPLE_EVERY)
        {
            return;
        }

        self.histogram.record(depth as u64, &self.attributes);
    }
}

impl<const N: usize> Clone for QueueDepth<N> {
    fn clone(&self) -> Self {
        Self {
            histogram: self.histogram.clone(),
            attributes: self.attributes.clone(),
            enqueued: AtomicU32::new(0),
        }
    }
}

/// Share of a busy 1 s window in which the IO pipeline waited for a thread, one record per thread and window.
pub fn io_blocked_ratio() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.io.blocked.ratio")
        .with_description("Share of a busy window in which the IO pipeline waited for a thread.")
        .with_unit("1")
        .with_boundaries(RATIO_BOUNDARIES.to_vec())
        .build()
}

/// Number of busy 1 s windows by the thread the IO pipeline waited for the most, `none` if it barely waited.
pub fn io_bottleneck() -> Counter<u64> {
    connlib_meter()
        .u64_counter("connlib.io.bottleneck")
        .with_description(
            "Number of busy windows by the thread the IO pipeline waited for the most.",
        )
        .with_unit("{window}")
        .build()
}

/// Share of a busy 1 s window that a thread spent on the CPU, one record per thread and window.
pub fn thread_busy_ratio() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("connlib.thread.busy.ratio")
        .with_description("Share of a busy window that a thread spent on the CPU.")
        .with_unit("1")
        .with_boundaries(RATIO_BOUNDARIES.to_vec())
        .build()
}

const RATIO_BOUNDARIES: [f64; 8] = [0.001, 0.01, 0.05, 0.1, 0.25, 0.5, 0.75, 1.0];

/// Duration of a single event-loop poll.
pub fn eventloop_poll_duration() -> Histogram<f64> {
    connlib_meter()
        .f64_histogram("eventloop.poll.duration")
        .with_description("Duration of a single event-loop poll.")
        .with_unit("s")
        .with_boundaries(vec![
            0.000_005, // 5µs
            0.000_010, // 10µs
            0.000_025, // 25µs
            0.000_050, // 50µs
            0.000_100, // 100µs
            0.000_250, // 250µs
            0.000_500, // 500µs
            0.001_000, // 1ms
            0.002_500, // 2.5ms
            0.005_000, // 5ms
            0.010_000, // 10ms
        ])
        .build()
}

/// Up/down counter of currently active relay allocations.
pub fn relay_active_allocations() -> UpDownCounter<i64> {
    relay_meter()
        .i64_up_down_counter("relay.active_allocations")
        .with_description("The number of active allocations")
        .with_unit("{allocation}")
        .build()
}

/// Counter of responses sent by the relay.
pub fn relay_responses() -> Counter<u64> {
    relay_meter()
        .u64_counter("relay.responses")
        .with_description("The number of responses")
        .with_unit("{response}")
        .build()
}

/// Counter of relayed packets by incoming IP version and ECN codepoint.
/// Includes Not-ECT packets to measure the proportion of ECN-capable traffic.
pub fn relay_packets() -> Counter<u64> {
    relay_meter()
        .u64_counter("relay.packets")
        .with_description("The number of relayed packets")
        .with_unit("{packet}")
        .build()
}

/// Counter of relayed payload bytes.
pub fn relay_bytes() -> Counter<u64> {
    relay_meter()
        .u64_counter("relay.bytes")
        .with_description("The number of relayed payload bytes")
        .with_unit("By")
        .build()
}

/// Counter of packets that exceeded their channel's throughput limit, by action taken.
pub fn relay_rate_limited_packets() -> Counter<u64> {
    relay_meter()
        .u64_counter("relay.rate_limited_packets")
        .with_description("The number of packets that exceeded their channel's throughput limit")
        .with_unit("{packet}")
        .build()
}

/// Counter of STUN requests dropped because their client exceeded its request rate.
pub fn relay_rate_limited_requests() -> Counter<u64> {
    relay_meter()
        .u64_counter("relay.rate_limited_requests")
        .with_description(
            "The number of STUN requests dropped because their client exceeded its request rate",
        )
        .with_unit("{request}")
        .build()
}

/// Histogram of relayed packet sizes, recorded on both the userspace and the XDP datapath.
///
/// Both call-sites build the instrument from this function so the metric definition
/// (name, unit, buckets) stays identical; tag each measurement with
/// `otel-attributes`' `relay_datapath_userspace` or `relay_datapath_xdp` to tell
/// the two datapaths apart.
pub fn relay_packet_size() -> Histogram<u64> {
    relay_meter()
        .u64_histogram("relay.packet.size")
        .with_description("Size of relayed packets")
        .with_unit("By")
        .with_boundaries(vec![
            100.0, 200.0, 300.0, 400.0, 500.0, 600.0, 700.0, 800.0, 900.0, 1000.0, 1100.0, 1200.0,
            1300.0, 1400.0, 1500.0,
        ])
        .build()
}

/// Histogram of the time the eBPF XDP program spent processing one relayed packet.
pub fn relay_xdp_processing_duration() -> Histogram<u64> {
    relay_meter()
        .u64_histogram("relay.xdp.processing.duration")
        .with_description("Time the eBPF XDP program spent processing one relayed packet")
        .with_unit("ns")
        .with_boundaries(vec![
            50.0, 100.0, 200.0, 500.0, 1_000.0, 2_000.0, 5_000.0, 10_000.0, 20_000.0, 50_000.0,
            100_000.0,
        ])
        .build()
}

fn connlib_meter() -> Meter {
    opentelemetry::global::meter("connlib")
}

fn relay_meter() -> Meter {
    opentelemetry::global::meter("relay")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn uptime_counts_late_alarms_as_asleep() {
        let start = jiff::Timestamp::UNIX_EPOCH;
        let mut uptime = Uptime::new(start);

        assert_eq!(
            uptime.advance(start + Duration::from_millis(1500), Duration::ZERO),
            (1, 0)
        );
        // Suspended for 1h, so the next alarm fired late.
        assert_eq!(
            uptime.advance(
                start + Duration::from_millis(3_602_000),
                Duration::from_secs(3600)
            ),
            (1, 3600)
        );
        assert_eq!(
            uptime.advance(start + Duration::from_millis(3_603_000), Duration::ZERO),
            (1, 0)
        );
    }
}
