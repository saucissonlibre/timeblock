//! `.tmb` format benchmarks: size vs Parquet, label-filtered series scans.
//!
//! ```text
//! cargo run --release -p tmb-bench -- size  [--series 100000] [--samples 240]
//! cargo run --release -p tmb-bench -- scan  [--series 100000] [--samples 240]
//! ```

mod generator;
mod parquet;

use std::sync::Arc;
use std::time::Instant;

use clap::{Parser, Subcommand};
use object_store::memory::InMemory;
use object_store::path::Path;
use object_store::{ObjectStore, ObjectStoreExt};
use tmb_core::{
    AttrKey, AttrOp, AttrFilter, AttrScope, BlockBuilder, BlockReader, ReadOptions, ScanQuery,
};

use generator::Config;

#[derive(Parser)]
#[command(name = "tmb-bench", about = ".tmb format benchmarks")]
struct Args {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Compare .tmb vs Parquet file sizes on the same synthetic dataset.
    Size {
        #[arg(long, default_value_t = 100_000)]
        series: usize,
        #[arg(long, default_value_t = 240)]
        samples: usize,
    },
    /// Build a .tmb block, then time label-filtered series scans.
    Scan {
        #[arg(long, default_value_t = 100_000)]
        series: usize,
        #[arg(long, default_value_t = 240)]
        samples: usize,
    },
}

fn fmt_bytes(n: u64) -> String {
    if n >= 1_000_000_000 {
        format!("{:.2} GB", n as f64 / 1e9)
    } else if n >= 1_000_000 {
        format!("{:.2} MB", n as f64 / 1e6)
    } else if n >= 1_000 {
        format!("{:.2} kB", n as f64 / 1e3)
    } else {
        format!("{n} B")
    }
}

async fn cmd_size(series: usize, samples: usize) {
    let cfg = Config { series, samples_per_series: samples };
    let total_rows = series * samples;
    println!("dataset: {series} series x {samples} samples = {total_rows} rows");
    println!();

    // --- .tmb ---
    let t = Instant::now();
    let mut builder = BlockBuilder::new();
    let mut buf = Vec::new();
    for i in 0..series as u64 {
        generator::samples(i, samples, &mut buf);
        builder.add(&generator::descriptor(i), &buf).unwrap();
    }
    let tmb_bytes = builder.finish().unwrap();
    let tmb_ms = t.elapsed().as_millis();
    let tmb_size = tmb_bytes.len() as u64;
    println!(".tmb   : {} ({} bytes)  write: {tmb_ms} ms", fmt_bytes(tmb_size), tmb_size);

    // --- Parquet ---
    let t = Instant::now();
    let tmp = std::env::temp_dir().join("tmb-bench-size.parquet");
    let stats = parquet::write_parquet(&cfg, &tmp).unwrap();
    let pq_ms = t.elapsed().as_millis();
    println!(
        "parquet: {} ({} bytes)  write: {pq_ms} ms",
        fmt_bytes(stats.bytes),
        stats.bytes
    );
    println!();

    let ratio = stats.bytes as f64 / tmb_size as f64;
    let bpr_tmb = tmb_size as f64 / total_rows as f64;
    let bpr_pq = stats.bytes as f64 / total_rows as f64;
    println!("ratio (parquet/.tmb): {ratio:.3}x");
    println!("bytes/row:  .tmb={bpr_tmb:.2}  parquet={bpr_pq:.2}");
}

async fn cmd_scan(series: usize, samples: usize) {
    println!("building .tmb block: {series} series x {samples} samples ...");
    let t = Instant::now();
    let mut builder = BlockBuilder::new();
    let mut buf = Vec::new();
    for i in 0..series as u64 {
        generator::samples(i, samples, &mut buf);
        builder.add(&generator::descriptor(i), &buf).unwrap();
    }
    let bytes = builder.finish().unwrap();
    println!("  built {} in {} ms", fmt_bytes(bytes.len() as u64), t.elapsed().as_millis());

    let store: Arc<dyn ObjectStore> = Arc::new(InMemory::new());
    let path = Path::from("bench.tmb");
    store.put(&path, bytes.into()).await.unwrap();
    let reader = BlockReader::open(store, path, ReadOptions::default()).await.unwrap();
    println!();

    // Benchmark: get all series for a single label value (e.g. service.name = "svc-00").
    let filters: Vec<(&str, AttrKey, AttrOp)> = vec![
        ("service.name = svc-00", AttrKey::new(AttrScope::Resource, "service.name"), AttrOp::Eq("svc-00".into())),
        ("namespace = ns-00", AttrKey::new(AttrScope::Resource, "k8s.namespace.name"), AttrOp::Eq("ns-00".into())),
        ("cluster = c0", AttrKey::new(AttrScope::Resource, "k8s.cluster.name"), AttrOp::Eq("c0".into())),
        (
            "service.name =~ svc-0[12]",
            AttrKey::new(AttrScope::Resource, "service.name"),
            AttrOp::Regex("svc-0[12]".into()),
        ),
        ("pod exists", AttrKey::new(AttrScope::Resource, "k8s.pod.name"), AttrOp::Exists),
    ];

    println!("{:<40} {:>10} {:>10} {:>10}", "filter", "rows", "series", "time");
    println!("{}", "-".repeat(76));
    for (label, key, op) in &filters {
        let q = ScanQuery {
            attr_filters: vec![AttrFilter { key: key.clone(), op: op.clone() }],
            ..Default::default()
        };
        // Warmup + 3 timed runs.
        let _ = reader.scan(&q).await.unwrap();
        let mut best_ms = f64::MAX;
        let mut total_rows = 0usize;
        let mut unique_series = std::collections::HashSet::new();
        for _ in 0..3 {
            let t = Instant::now();
            let batches = reader.scan(&q).await.unwrap();
            let ms = t.elapsed().as_secs_f64() * 1000.0;
            best_ms = best_ms.min(ms);
            total_rows = batches.iter().map(|b| b.num_rows()).sum();
            for b in &batches {
                if let Some(h) = b.column_by_name("series_hash") {
                    let a = h.as_any().downcast_ref::<arrow::array::UInt64Array>().unwrap();
                    for i in 0..a.len() {
                        unique_series.insert(a.value(i));
                    }
                }
            }
        }
        println!("{:<40} {:>10} {:>10} {:>8.1} ms", label, total_rows, unique_series.len(), best_ms);
    }
}

#[tokio::main]
async fn main() {
    let args = Args::parse();
    match args.command {
        Command::Size { series, samples } => cmd_size(series, samples).await,
        Command::Scan { series, samples } => cmd_scan(series, samples).await,
    }
}
