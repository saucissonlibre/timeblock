//! S3 HTTP request counting for label-filtered series queries.
//!
//! Measures real request counts for `.tmb` (via `CountingObjectStore` + `BlockReader`)
//! and models the request patterns for Cortex-style Parquet and TSDB based on
//! how those systems actually access object storage.
//!
//! The Parquet model follows the Cortex/Mimir Parquet-based Storage proposal
//! (April 2025): two files per block — a labels file (one row per series,
//! sorted by metric name) and a chunks file (same row order, Gorilla-encoded
//! chunk bytes in time-sliced columns).
//!
//! Query pattern modelled: "get all series where <label> = <value>", returning
//! (timestamp, value) pairs for matching series — the classic observability query.

use std::sync::Arc;

use object_store::memory::InMemory;
use object_store::path::Path;
use object_store::{ObjectStore, ObjectStoreExt};
use tmb_core::{
    AttrFilter, AttrKey, AttrOp, AttrScope, BlockBuilder, BlockReader, CountingObjectStore, ReadOptions, ScanQuery,
};

use crate::k8s_generator::{self, K8sConfig};
use crate::tsdb;

pub struct QueryResult {
    pub label: String,
    pub matching_series: usize,
    pub matching_rows: usize,
    /// HTTP requests (GET/HEAD/LIST) against S3.
    pub http_requests: u64,
    /// Bytes transferred from S3.
    pub bytes_read: u64,
}

pub struct FormatQueryStats {
    pub format: String,
    pub queries: Vec<QueryResult>,
}

/// A label-filtered query to benchmark.
pub struct QueryDef {
    pub label: String,
    pub key: AttrKey,
    pub op: AttrOp,
    /// Expected fraction of series matching (for modelling other formats).
    pub selectivity: f64,
    /// Whether this query matches the Cortex sort order (metric name).
    /// Queries matching the sort order have contiguous matching series;
    /// others are scattered across the file.
    pub matches_sort_order: bool,
}

fn rk(name: &str) -> AttrKey {
    AttrKey::new(AttrScope::Resource, name)
}

/// The classic set of k8s observability label queries.
pub fn standard_queries() -> Vec<QueryDef> {
    vec![
        QueryDef {
            label: "service.name = svc-001".into(),
            key: rk("service.name"),
            op: AttrOp::Eq("svc-001".into()),
            selectivity: 1.0 / 80.0,
            matches_sort_order: false,
        },
        QueryDef {
            label: "namespace = ns-00".into(),
            key: rk("k8s.namespace.name"),
            op: AttrOp::Eq("ns-00".into()),
            selectivity: 1.0 / 20.0,
            matches_sort_order: false,
        },
        QueryDef {
            label: "cluster = c0".into(),
            key: rk("k8s.cluster.name"),
            op: AttrOp::Eq("c0".into()),
            selectivity: 1.0 / 3.0,
            matches_sort_order: false,
        },
        QueryDef {
            label: "node = node-000".into(),
            key: rk("k8s.node.name"),
            op: AttrOp::Eq("node-000".into()),
            selectivity: 1.0 / 120.0,
            matches_sort_order: false,
        },
        QueryDef {
            label: "service.name =~ svc-00[12]".into(),
            key: rk("service.name"),
            op: AttrOp::Regex("svc-00[12]".into()),
            selectivity: 2.0 / 80.0,
            matches_sort_order: false,
        },
        QueryDef {
            label: "pod exists (all series)".into(),
            key: rk("k8s.pod.name"),
            op: AttrOp::Exists,
            selectivity: 0.86,
            matches_sort_order: false,
        },
        QueryDef {
            label: "metric = container_cpu_usage_seconds".into(),
            key: rk("__metric__"),
            op: AttrOp::Eq("container_cpu_usage_seconds".into()),
            selectivity: 0.19,
            matches_sort_order: true, // sorted by metric name!
        },
    ]
}

// ---------------------------------------------------------------------------
// .tmb: real measurement via CountingObjectStore
// ---------------------------------------------------------------------------

pub async fn measure_tmb_requests(cfg: &K8sConfig) -> FormatQueryStats {
    let total = cfg.series;
    println!("  building .tmb block: {} series x {} samples ...", total, cfg.samples_per_series);
    let mut builder = BlockBuilder::new();
    let mut buf = Vec::new();
    for i in 0..total as u64 {
        k8s_generator::samples(i, cfg.samples_per_series, total, &mut buf);
        builder.add(&k8s_generator::descriptor(i, total), &buf).unwrap();
    }
    let bytes = builder.finish().unwrap();
    let file_size = bytes.len() as u64;
    println!("  .tmb file size: {} bytes", file_size);

    let inner: Arc<dyn ObjectStore> = Arc::new(InMemory::new());
    let store = CountingObjectStore::new(inner);
    let path = Path::from("bench.tmb");
    store.put(&path, bytes.into()).await.unwrap();

    let queries = standard_queries();
    let mut results = Vec::new();

    for qdef in &queries {
        if qdef.key.name == "__metric__" {
            let metric_name = match &qdef.op {
                AttrOp::Eq(v) => v.clone(),
                _ => continue,
            };
            store.reset();
            let reader =
                BlockReader::open(Arc::new(store.clone()), path.clone(), ReadOptions::default()).await.unwrap();
            let open_snap = store.snapshot();
            store.reset();

            let query = ScanQuery { metric_names: Some(vec![metric_name]), ..Default::default() };
            let batches = reader.scan(&query).await.unwrap();
            let snap = store.snapshot();
            let rows: usize = batches.iter().map(|b| b.num_rows()).sum();
            let mut series_set = std::collections::HashSet::new();
            for b in &batches {
                if let Some(h) = b.column_by_name("series_hash") {
                    let a = h.as_any().downcast_ref::<arrow::array::UInt64Array>().unwrap();
                    for i in 0..a.len() {
                        series_set.insert(a.value(i));
                    }
                }
            }
            results.push(QueryResult {
                label: qdef.label.clone(),
                matching_series: series_set.len(),
                matching_rows: rows,
                http_requests: open_snap.gets() + open_snap.head_calls + snap.gets() + snap.head_calls,
                bytes_read: open_snap.bytes_read + snap.bytes_read,
            });
            continue;
        }

        store.reset();
        let reader = BlockReader::open(Arc::new(store.clone()), path.clone(), ReadOptions::default()).await.unwrap();
        let open_snap = store.snapshot();
        store.reset();

        let query = ScanQuery {
            attr_filters: vec![AttrFilter { key: qdef.key.clone(), op: qdef.op.clone() }],
            ..Default::default()
        };
        let batches = reader.scan(&query).await.unwrap();
        let snap = store.snapshot();
        let rows: usize = batches.iter().map(|b| b.num_rows()).sum();
        let mut series_set = std::collections::HashSet::new();
        for b in &batches {
            if let Some(h) = b.column_by_name("series_hash") {
                let a = h.as_any().downcast_ref::<arrow::array::UInt64Array>().unwrap();
                for i in 0..a.len() {
                    series_set.insert(a.value(i));
                }
            }
        }
        results.push(QueryResult {
            label: qdef.label.clone(),
            matching_series: series_set.len(),
            matching_rows: rows,
            http_requests: open_snap.gets() + open_snap.head_calls + snap.gets() + snap.head_calls,
            bytes_read: open_snap.bytes_read + snap.bytes_read,
        });
    }

    FormatQueryStats { format: ".tmb".into(), queries: results }
}

// ---------------------------------------------------------------------------
// Cortex-style Parquet: modelled S3 request pattern (two-file layout)
// ---------------------------------------------------------------------------

/// Model Cortex-style Parquet S3 requests for a label-filtered query.
///
/// Access pattern for `service.name = "svc-001"`:
///
/// 1. Labels file footer (1 suffix GET) — schema + row group statistics
/// 2. Labels file data (1 range GET) — the entire labels file is small
///    (50k rows, dictionary-encoded), fits in one read. Filter is applied
///    in-memory to find matching series IDs.
/// 3. Chunks file footer (1 suffix GET)
/// 4. Chunks file data for matching series only:
///    - If the query matches the sort order (metric name): matching series
///      are contiguous → 1-2 range GETs.
///    - Otherwise: matching series are scattered. Each matching series needs
///      a range GET for its chunk bytes, but S3 coalescing merges nearby
///      ranges (1 MiB gap). The number of resulting GETs depends on the
///      density of matching series.
///
/// Returns (requests, bytes_read).
pub fn model_cortex_parquet_requests(
    cfg: &K8sConfig,
    labels_size: u64,
    chunks_size: u64,
    selectivity: f64,
    matches_sort_order: bool,
) -> (u64, u64) {
    let num_series = cfg.series as u64;
    let matching_series = (num_series as f64 * selectivity).max(1.0) as u64;

    // Bytes per series row in each file.
    let labels_row_bytes = labels_size / num_series.max(1);
    let chunks_row_bytes = chunks_size / num_series.max(1);

    // --- Labels file access ---
    // Footer: small suffix GET.
    let labels_footer = 8_192u64;
    // Data: read the entire labels file (it's small — 50k dictionary-encoded rows).
    // With page-level statistics and sorting by metric name, a metric-name query
    // could skip some row groups, but for simplicity we read the whole file.
    // The labels file is typically 1 row group at this scale.
    let mut requests: u64 = 2; // footer + data
    let mut bytes_read: u64 = labels_footer + labels_size;

    // --- Chunks file access ---
    let chunks_footer = 8_192u64;
    requests += 1; // chunks footer
    bytes_read += chunks_footer;

    if matches_sort_order {
        // Matching series are contiguous (sorted by metric name).
        // Read one contiguous range covering all matching series.
        let matching_bytes = matching_series * chunks_row_bytes;
        requests += 1;
        bytes_read += matching_bytes;
    } else {
        // Matching series are scattered across the file.
        //
        // A well-designed query engine issues targeted range reads at Parquet
        // page granularity, NOT naive S3 coalescing that would read the entire
        // file. We model page-level reads: Parquet targets ~256 KB pages, so
        // each page holds ~256KB / chunks_row_bytes series. Matching series
        // within the same page share one GET. The expected number of distinct
        // pages hit follows a birthday-paradox occupancy model.
        const PAGE_BYTES: u64 = 256 * 1024;
        let rows_per_page = (PAGE_BYTES / chunks_row_bytes.max(1)).max(1);
        let total_pages = num_series.div_ceil(rows_per_page).max(1);

        let p = 1.0 / total_pages as f64;
        let pages_hit = if matching_series > 0 {
            (total_pages as f64 * (1.0 - (1.0 - p).powi(matching_series as i32))).ceil() as u64
        } else {
            0
        };
        let pages_hit = pages_hit.max(1).min(total_pages);

        requests += pages_hit;
        // Each page read fetches the full compressed page (overfetch within page).
        let page_file_bytes = chunks_size / total_pages;
        bytes_read += pages_hit * page_file_bytes;
    }

    let _ = labels_row_bytes;
    (requests, bytes_read)
}

// ---------------------------------------------------------------------------
// TSDB: modelled via Thanos Store Gateway pattern (in tsdb.rs)
// ---------------------------------------------------------------------------

pub fn model_all_formats(cfg: &K8sConfig, labels_size: u64, chunks_size: u64) -> Vec<FormatQueryStats> {
    let queries = standard_queries();
    let mut results = Vec::new();

    // Cortex-style Parquet.
    {
        let mut qs = Vec::new();
        for qdef in &queries {
            let (reqs, bytes) =
                model_cortex_parquet_requests(cfg, labels_size, chunks_size, qdef.selectivity, qdef.matches_sort_order);
            let matching_series = (cfg.series as f64 * qdef.selectivity) as usize;
            let matching_rows = matching_series * cfg.samples_per_series;
            qs.push(QueryResult {
                label: qdef.label.clone(),
                matching_series,
                matching_rows,
                http_requests: reqs,
                bytes_read: bytes,
            });
        }
        results.push(FormatQueryStats { format: "Parquet (Cortex)".into(), queries: qs });
    }

    // TSDB (Thanos on S3).
    {
        let mut qs = Vec::new();
        for qdef in &queries {
            let matching_series = (cfg.series as f64 * qdef.selectivity) as usize;
            let matching_rows = matching_series * cfg.samples_per_series;
            let (cold_reqs, _warm_reqs, cold_bytes, _warm_bytes) = tsdb::model_tsdb_s3_requests(cfg, matching_series);
            qs.push(QueryResult {
                label: qdef.label.clone(),
                matching_series,
                matching_rows,
                http_requests: cold_reqs,
                bytes_read: cold_bytes,
            });
        }
        results.push(FormatQueryStats { format: "TSDB (Thanos)".into(), queries: qs });
    }

    results
}
