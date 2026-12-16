#![allow(clippy::unwrap_used, clippy::print_stdout)]

#[cfg(feature = "poc-mimalloc")]
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use std::{sync::Arc, time::Duration};

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use otel_metrics_export::Exporter;
use secrecy::SecretString;
use socket_factory::{SocketFactory, TcpSocket};

#[tokio::main]
async fn main() {
    let mut args = std::env::args().skip(1);
    let mode = args.next().unwrap_or_else(|| "tls".into()); // tls | refused
    let iters: usize = args.next().map(|s| s.parse().unwrap()).unwrap_or(2000);
    let gap_ms: u64 = args.next().map(|s| s.parse().unwrap()).unwrap_or(0);
    let factory_kind = args.next().unwrap_or_else(|| "plain".into()); // plain | bin-shared

    let log = std::fs::File::create(std::env::temp_dir().join("poc-retry.log")).unwrap();
    tracing_subscriber::fmt()
        .with_env_filter("debug")
        .with_writer(Arc::new(log))
        .init();

    otel_metrics_export::install_meter_provider(|b| b);
    let counter = opentelemetry::global::meter("poc").u64_counter("poc.counter").build();

    // A listener that closes every connection fails the TLS handshake; no listener means refused.
    let port = if mode == "tls" {
        let v4 = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = v4.local_addr().unwrap().port();
        tokio::spawn(accept_and_close(v4));
        if let Ok(v6) = tokio::net::TcpListener::bind(("::1", port)).await {
            tokio::spawn(accept_and_close(v6));
        }
        port
    } else {
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };

    let factory: Arc<dyn SocketFactory<TcpSocket>> = match factory_kind.as_str() {
        #[cfg(any(windows, target_os = "linux"))]
        "bin-shared" => Arc::new(bin_shared::platform::tcp_socket_factory),
        _ => Arc::new(socket_factory::tcp),
    };
    let exporter = Exporter::spawn(factory);
    let payload = URL_SAFE_NO_PAD.encode(r#"{"exp":4102444800}"#);
    exporter.configure(
        Some(&format!("https://localhost:{port}/v1/metrics")),
        10,
        Some(SecretString::from(format!("e30.{payload}.sig"))),
        vec!["poc.*".into()],
    );
    let handle = exporter.handle();

    let alloc = if cfg!(feature = "poc-mimalloc") { "mimalloc" } else { "system" };
    let label = format!("otlp-{mode}-{factory_kind}-gap{gap_ms}");
    for _ in 0..50 {
        counter.add(1, &[]);
        handle.flush().await;
    }
    let start = process_memory::usage().unwrap();
    let t = std::time::Instant::now();
    for i in 1..=iters {
        counter.add(1, &[]);
        handle.flush().await;
        if gap_ms > 0 {
            tokio::time::sleep(Duration::from_millis(gap_ms)).await;
        }
        if i % (iters / 10).max(1) == 0 {
            println!("{label} {alloc}: iter {i} {:?} private {} KB", t.elapsed(), process_memory::usage().unwrap() / 1024);
        }
    }
    let end = process_memory::usage().unwrap();
    println!(
        "SUMMARY os={} alloc={alloc} scenario={label} iters={iters} start_mb={:.1} end_mb={:.1} kb_per_iter={:.2}",
        std::env::consts::OS,
        start as f64 / 1048576.0,
        end as f64 / 1048576.0,
        (end as f64 - start as f64) / 1024.0 / iters as f64
    );
}

async fn accept_and_close(l: tokio::net::TcpListener) {
    loop {
        let (s, _) = l.accept().await.unwrap();
        drop(s);
    }
}
