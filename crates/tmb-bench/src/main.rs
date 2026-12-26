//! `.tmb` format benchmarks: size vs Parquet, label-filtered series scans.
//!
//! ```text
//! cargo run --release -p tmb-bench -- size  [--series 100000] [--samples 240]
//! cargo run --release -p tmb-bench -- scan  [--series 100000] [--samples 240]
//! cargo run --release -p tmb-bench -- k8s   [--series 50000] [--samples 240]
//! ```

mod cortex_parquet;
mod dict_spike;
mod generator;
mod k8s_generator;
mod parquet;
mod s3http;
mod tsdb;

use std::sync::Arc;
use std::time::Instant;

use clap::{Parser, Subcommand};
use object_store::memory::InMemory;
use object_store::path::Path;
use object_store::{ObjectStore, ObjectStoreExt};
use tmb_core::{AttrFilter, AttrKey, AttrOp, AttrScope, BlockBuilder, BlockReader, ReadOptions, ScanQuery};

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
    /// Full k8s observability benchmark: size + S3 HTTP requests across
    /// .tmb, Cortex-style Parquet, and TSDB for a realistic 1h / 50k-series dataset.
    K8s {
        #[arg(long, default_value_t = 50_000)]
        series: usize,
        #[arg(long, default_value_t = 240)]
        samples: usize,
    },
    /// Spike: measure zstd dictionary benefit for chunk compression.
    /// Compares per-chunk vs dictionary vs cross-chunk compression strategies.
    Dict {
        #[arg(long, default_value_t = 50_000)]
        series: usize,
        #[arg(long, default_value_t = 240)]
        samples: usize,
    },
}

pub(crate) fn fmt_bytes(n: u64) -> String {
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
    println!("parquet: {} ({} bytes)  write: {pq_ms} ms", fmt_bytes(stats.bytes), stats.bytes);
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
        let q = ScanQuery { attr_filters: vec![AttrFilter { key: key.clone(), op: op.clone() }], ..Default::default() };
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

async fn cmd_k8s(series: usize, samples: usize) {
    let cfg = k8s_generator::K8sConfig { series, samples_per_series: samples };
    let total_rows = series * samples;
    let hours = samples as f64 * 15.0 / 3600.0;

    println!("=== k8s Observability Benchmark ===");
    println!("dataset: {series} series x {samples} samples = {total_rows} rows ({hours:.1}h at 15s interval)");
    println!();

    // Show category breakdown.
    println!("metric categories:");
    let mut cat_counts: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for i in 0..series as u64 {
        let cat = k8s_generator::category_of(i, series);
        *cat_counts.entry(cat.name()).or_default() += 1;
    }
    let mut cats: Vec<_> = cat_counts.iter().collect();
    cats.sort_by_key(|(_, c)| std::cmp::Reverse(*c));
    for (name, count) in &cats {
        println!("  {:<20} {:>7} series ({:.0}%)", name, count, **count as f64 / series as f64 * 100.0);
    }
    println!();

    // --- Size comparison ---
    println!("--- File Size Comparison ---");
    println!();

    // .tmb
    let t = Instant::now();
    let mut builder = BlockBuilder::new();
    let mut buf = Vec::new();
    for i in 0..series as u64 {
        k8s_generator::samples(i, samples, series, &mut buf);
        builder.add(&k8s_generator::descriptor(i, series), &buf).unwrap();
    }
    let tmb_bytes = builder.finish().unwrap();
    let tmb_size = tmb_bytes.len() as u64;
    println!(".tmb   : {} ({} bytes)  write: {} ms", fmt_bytes(tmb_size), tmb_size, t.elapsed().as_millis());

    // Cortex-style Parquet (two files: labels + chunks)
    let t = Instant::now();
    let cortex_stats = cortex_parquet::write_cortex_parquet(&cfg).unwrap();
    println!(
        "parquet: {} ({} bytes)  write: {} ms  [labels={}, chunks={}]",
        fmt_bytes(cortex_stats.total_bytes),
        cortex_stats.total_bytes,
        t.elapsed().as_millis(),
        fmt_bytes(cortex_stats.labels_bytes),
        fmt_bytes(cortex_stats.chunks_bytes),
    );
    println!("         (Cortex/Mimir proposal layout: labels file = 1 row/series sorted by metric name,");
    println!("          chunks file = Gorilla-encoded chunk bytes in time-sliced columns)");

    // TSDB (modelled)
    let t = Instant::now();
    let tsdb_stats = tsdb::model_tsdb_block(&cfg);
    println!(
        "tsdb   : {} ({} bytes)  model: {} ms  [chunks={} ({} chunks), index={}, meta={}]",
        fmt_bytes(tsdb_stats.total_bytes),
        tsdb_stats.total_bytes,
        t.elapsed().as_millis(),
        fmt_bytes(tsdb_stats.chunk_bytes),
        tsdb_stats.num_chunks,
        fmt_bytes(tsdb_stats.index_bytes),
        fmt_bytes(tsdb_stats.meta_bytes),
    );
    println!();

    // Size ratio table.
    println!("{:<20} {:>12} {:>12} {:>10}", "format", "size", "bytes/row", "vs .tmb");
    println!("{}", "-".repeat(58));
    let bpr = |s: u64| s as f64 / total_rows as f64;
    println!("{:<20} {:>12} {:>12.2} {:>10.3}x", ".tmb", fmt_bytes(tmb_size), bpr(tmb_size), 1.0);
    println!(
        "{:<20} {:>12} {:>12.2} {:>10.3}x",
        "parquet (Cortex)",
        fmt_bytes(cortex_stats.total_bytes),
        bpr(cortex_stats.total_bytes),
        cortex_stats.total_bytes as f64 / tmb_size as f64
    );
    println!(
        "{:<20} {:>12} {:>12.2} {:>10.3}x",
        "tsdb (modelled)",
        fmt_bytes(tsdb_stats.total_bytes),
        bpr(tsdb_stats.total_bytes),
        tsdb_stats.total_bytes as f64 / tmb_size as f64
    );
    println!();
    println!("Note: Vortex is not included — the Vortex Rust API (v0.99) is not mature");
    println!("enough for external use (requires non-public session internals).");
    println!();

    // --- S3 HTTP request comparison ---
    println!("--- S3 HTTP Requests: label-filtered series queries ---");
    println!();

    // .tmb: real measurement.
    println!("measuring .tmb requests (real, via CountingObjectStore) ...");
    let tmb_query_stats = s3http::measure_tmb_requests(&cfg).await;

    // Other formats: modelled.
    let other_stats = s3http::model_all_formats(&cfg, cortex_stats.labels_bytes, cortex_stats.chunks_bytes);

    // Print combined table.
    let all_stats: Vec<&s3http::FormatQueryStats> =
        std::iter::once(&tmb_query_stats).chain(other_stats.iter()).collect();

    // Header.
    print!("{:<38}", "query");
    for fs in &all_stats {
        print!("{:>22}", fs.format);
    }
    println!();
    print!("{:<38}", "");
    for _ in &all_stats {
        print!("{:>10} {:>10}", "reqs", "MB read");
    }
    println!();
    println!("{}", "-".repeat(38 + 22 * all_stats.len()));

    for (qi, tmb_q) in tmb_query_stats.queries.iter().enumerate() {
        print!("{:<38}", tmb_q.label);
        for fs in &all_stats {
            if let Some(q) = fs.queries.get(qi) {
                print!("{:>10} {:>10.1}", q.http_requests, q.bytes_read as f64 / 1e6);
            } else {
                print!("{:>10} {:>10}", "-", "-");
            }
        }
        println!();
    }
    println!();

    // Summary: requests for a typical single-label equality query.
    println!("--- Summary: 'service.name = svc-001' (1/80 of series) ---");
    for fs in &all_stats {
        if let Some(q) = fs.queries.first() {
            println!(
                "  {:<20} {:>5} HTTP requests, {:>8.1} MB read, {} series / {} rows matched",
                fs.format,
                q.http_requests,
                q.bytes_read as f64 / 1e6,
                q.matching_series,
                q.matching_rows,
            );
        }
    }
    println!();
    println!("--- Summary: 'metric = container_cpu_usage_seconds' (matches Cortex sort order) ---");
    for fs in &all_stats {
        if let Some(q) = fs.queries.last() {
            println!(
                "  {:<20} {:>5} HTTP requests, {:>8.1} MB read, {} series / {} rows matched",
                fs.format,
                q.http_requests,
                q.bytes_read as f64 / 1e6,
                q.matching_series,
                q.matching_rows,
            );
        }
    }
}

#[tokio::main]
async fn main() {
    let args = Args::parse();
    match args.command {
        Command::Size { series, samples } => cmd_size(series, samples).await,
        Command::Scan { series, samples } => cmd_scan(series, samples).await,
        Command::K8s { series, samples } => cmd_k8s(series, samples).await,
        Command::Dict { series, samples } => dict_spike::cmd_dict(series, samples),
    }
}
