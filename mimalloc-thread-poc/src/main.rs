#[cfg(feature = "mimalloc")]
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use std::time::Duration;

#[cfg(windows)]
fn private_bytes() -> u64 {
    #[repr(C)]
    #[derive(Default)]
    struct Counters {
        cb: u32,
        page_fault_count: u32,
        peak_working_set: usize,
        working_set: usize,
        quota_peak_paged: usize,
        quota_paged: usize,
        quota_peak_nonpaged: usize,
        quota_nonpaged: usize,
        pagefile: usize,
        peak_pagefile: usize,
        private_usage: usize,
    }
    unsafe extern "system" {
        fn GetCurrentProcess() -> isize;
        fn K32GetProcessMemoryInfo(p: isize, c: *mut Counters, cb: u32) -> i32;
    }
    let mut c = Counters::default();
    c.cb = size_of::<Counters>() as u32;
    unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut c, c.cb) };
    c.private_usage as u64
}

#[cfg(not(windows))]
fn private_bytes() -> u64 {
    let s = std::fs::read_to_string("/proc/self/statm").unwrap();
    s.split_whitespace().nth(1).unwrap().parse::<u64>().unwrap() * 4096
}

fn work() -> Vec<String> {
    let kept: Vec<String> = (0..8).map(|i| format!("kept-{i}-{}", "x".repeat(100))).collect();
    for i in 0..16 {
        let v = vec![i as u8; 64 + i * 32];
        std::hint::black_box(&v);
    }
    kept
}

fn main() {
    let scenario = std::env::args().nth(1).unwrap_or_else(|| "thread".into());
    let iters: usize = std::env::args().nth(2).map(|s| s.parse().unwrap()).unwrap_or(20_000);
    let alloc = if cfg!(feature = "mimalloc") { "mimalloc" } else { "system" };

    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .thread_keep_alive(Duration::from_millis(5))
        .enable_all()
        .build()
        .unwrap();

    // Warm up so one-time allocations don't count.
    let mut held = Vec::new();
    for _ in 0..100 {
        step(&scenario, &rt, &mut held);
    }
    let start = private_bytes();
    println!("{scenario} {alloc}: start {start}");
    for i in 1..=iters {
        step(&scenario, &rt, &mut held);
        if i % 1000 == 0 {
            println!("{scenario} {alloc}: iter {i} private {} KB", private_bytes() / 1024);
        }
    }
    let end = private_bytes();
    let delta = end as f64 - start as f64;
    println!(
        "SUMMARY os={} alloc={alloc} scenario={scenario} start_mb={:.1} end_mb={:.1} kb_per_thread={:.2}",
        std::env::consts::OS,
        start as f64 / 1048576.0,
        end as f64 / 1048576.0,
        delta / 1024.0 / iters as f64
    );
}

fn step(scenario: &str, rt: &tokio::runtime::Runtime, held: &mut Vec<Vec<String>>) {
    match scenario {
        "thread" => {
            let kept = std::thread::spawn(work).join().unwrap();
            held.push(kept);
            if held.len() > 4 {
                held.remove(0);
            }
        }
        "tokio" => rt.block_on(async {
            let addrs = tokio::net::lookup_host("localhost:80").await.unwrap().count();
            std::hint::black_box(addrs);
            // Past the keep-alive, so the blocking thread exits.
            tokio::time::sleep(Duration::from_millis(15)).await;
        }),
        _ => panic!("unknown scenario"),
    }
}
