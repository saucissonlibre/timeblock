//! S3 HTTP request counting for label-filtered series queries.
//!
//! Measures real request counts for `.tmb` (via `CountingObjectStore` + `BlockReader`)
//! and models the request patterns for Parquet, Vortex, and TSDB based on how
//! typical query engines (DataFusion/Athena for columnar, Thanos for TSDB) access
//! each format on S3.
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
        },
        QueryDef {
            label: "namespace = ns-00".into(),
            key: rk("k8s.namespace.name"),
            op: AttrOp::Eq("ns-00".into()),
            selectivity: 1.0 / 20.0,
        },
        QueryDef {
            label: "cluster = c0".into(),
            key: rk("k8s.cluster.name"),
            op: AttrOp::Eq("c0".into()),
            selectivity: 1.0 / 3.0,
        },
        QueryDef {
            label: "node = node-000".into(),
            key: rk("k8s.node.name"),
            op: AttrOp::Eq("node-000".into()),
            selectivity: 1.0 / 120.0,
        },
        QueryDef {
            label: "service.name =~ svc-00[12]".into(),
            key: rk("service.name"),
            op: AttrOp::Regex("svc-00[12]".into()),
            selectivity: 2.0 / 80.0,
        },
        QueryDef {
            label: "pod exists (all series)".into(),
            key: rk("k8s.pod.name"),
            op: AttrOp::Exists,
            selectivity: 0.86, // most categories have pod name
        },
        QueryDef {
            label: "metric = container_cpu_usage_seconds".into(),
            key: rk("__metric__"),
            op: AttrOp::Eq("container_cpu_usage_seconds".into()),
            selectivity: 0.19, // ~19% of series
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
        // Skip metric-name pseudo-filter for .tmb (handled via ScanQuery.metric_names).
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
// Parquet: modelled S3 request pattern
// ---------------------------------------------------------------------------

/// Model Parquet S3 requests for a label-filtered query.
///
/// A query engine (DataFusion, Athena, etc.) accessing Parquet on S3:
/// 1. Suffix GET for footer (contains all column chunk metadata + statistics)
/// 2. For the filter column: read dictionary page + data pages.
///    With min/max statistics on dictionary-encoded columns, the engine can
///    prune row groups whose dictionary doesn't contain the target value.
///    But for an equality filter, it typically must read the filter column's
///    data pages for ALL row groups (no bloom filter by default).
/// 3. For matching row groups: read projected columns (timestamp, value, hash).
///
/// Row group size = 131072 rows (same as the benchmark writer).
pub fn model_parquet_requests(cfg: &K8sConfig, file_size: u64, selectivity: f64) -> (u64, u64) {
    let total_rows = (cfg.series * cfg.samples_per_series) as u64;
    let row_group_rows: u64 = 131_072;
    let num_row_groups = total_rows.div_ceil(row_group_rows);

    // Rough bytes per row group (file is evenly distributed across row groups).
    let bytes_per_rg = file_size / num_row_groups.max(1);

    // Number of attribute columns + core columns in the wide layout.
    let num_cols = 6 + k8s_generator::all_attr_keys(cfg.series).len() as u64;

    // 1. Footer: suffix GET (~8 bytes + footer length, typically < 1 MB for this size).
    let footer_bytes = (file_size / 100).clamp(8_192, 1_000_000);
    let mut requests: u64 = 1;
    let mut bytes_read: u64 = footer_bytes;

    // 2. Filter column scan: read the filter column's chunk from every row group.
    //    Column chunks for the same column across row groups are NOT contiguous
    //    (separated by other columns), so each is a separate range GET.
    //    Filter column is ~1/num_cols of the data.
    let filter_col_bytes_per_rg = bytes_per_rg / num_cols;
    requests += num_row_groups;
    bytes_read += filter_col_bytes_per_rg * num_row_groups;

    // 3. Projected columns for matching row groups.
    //    Matching rows are spread across row groups proportional to selectivity.
    //    With random distribution, nearly all row groups have at least one match
    //    unless selectivity is very low.
    let matching_row_groups = if selectivity * row_group_rows as f64 >= 1.0 {
        num_row_groups
    } else {
        (selectivity * total_rows as f64).ceil() as u64
    };
    // Project 3 core columns: timestamp_ns, value, series_hash.
    let projected_cols = 3u64;
    requests += matching_row_groups * projected_cols;
    bytes_read += (bytes_per_rg / num_cols) * projected_cols * matching_row_groups;

    (requests, bytes_read)
}

// ---------------------------------------------------------------------------
// Vortex: modelled S3 request pattern
// ---------------------------------------------------------------------------

/// Model Vortex S3 requests for a label-filtered query.
///
/// Vortex layout is similar to Parquet (column chunks + footer), but:
/// - Zone maps (min/max per chunk) enable chunk-level pruning for range filters
/// - Dictionary-encoded columns store the dictionary once per file
/// - For equality filters on dictionary columns: read dictionary + indexes
///
/// Vortex typically uses larger chunks than Parquet row groups, so fewer
/// range GETs are needed. We model 8 MB chunks (Vortex default target).
pub fn model_vortex_requests(cfg: &K8sConfig, file_size: u64, selectivity: f64) -> (u64, u64) {
    let total_rows = (cfg.series * cfg.samples_per_series) as u64;
    let num_cols = 6 + k8s_generator::all_attr_keys(cfg.series).len() as u64;

    // Vortex targets ~8 MB per chunk for column data.
    let bytes_per_row = file_size / total_rows.max(1);
    let rows_per_chunk = (8 * 1024 * 1024) / bytes_per_row.max(1);
    let num_chunks = total_rows.div_ceil(rows_per_chunk.max(1));

    // 1. Footer: suffix GET (Vortex footer is compact, ~64 KB typical).
    let footer_bytes = 65_536u64;
    let mut requests: u64 = 1;
    let mut bytes_read: u64 = footer_bytes;

    // 2. Filter column: with zone maps + dictionary encoding, Vortex can prune
    //    chunks whose dictionary doesn't contain the value. For an equality filter
    //    on a low-cardinality column, only chunks containing that value are read.
    //    Model: read the dictionary (1 GET) + matching chunks' indexes.
    let dict_bytes = 4_096u64; // dictionary for ~80 services is tiny
    requests += 1; // dictionary GET
    bytes_read += dict_bytes;

    // For matching chunks, read the filter column's index/data.
    let matching_chunks = if selectivity * rows_per_chunk as f64 >= 1.0 {
        num_chunks
    } else {
        (selectivity * total_rows as f64 / rows_per_chunk as f64).ceil() as u64
    };
    let col_bytes_per_chunk = (file_size - footer_bytes) / num_cols / num_chunks.max(1);
    requests += matching_chunks;
    bytes_read += col_bytes_per_chunk * matching_chunks;

    // 3. Projected columns for matching chunks.
    let projected_cols = 3u64;
    requests += matching_chunks * projected_cols;
    bytes_read += col_bytes_per_chunk * projected_cols * matching_chunks;

    (requests, bytes_read)
}

// ---------------------------------------------------------------------------
// TSDB: modelled via Thanos Store Gateway pattern (in tsdb.rs)
// ---------------------------------------------------------------------------

pub fn model_all_formats(cfg: &K8sConfig, parquet_size: u64, vortex_size: u64) -> Vec<FormatQueryStats> {
    let queries = standard_queries();
    let tsdb_stats = tsdb::model_tsdb_block(cfg);
    let mut results = Vec::new();

    // Parquet.
    {
        let mut qs = Vec::new();
        for qdef in &queries {
            let (reqs, bytes) = model_parquet_requests(cfg, parquet_size, qdef.selectivity);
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
        results.push(FormatQueryStats { format: "Parquet".into(), queries: qs });
    }

    // Vortex.
    {
        let mut qs = Vec::new();
        for qdef in &queries {
            let (reqs, bytes) = model_vortex_requests(cfg, vortex_size, qdef.selectivity);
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
        results.push(FormatQueryStats { format: "Vortex".into(), queries: qs });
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

    let _ = tsdb_stats;
    results
}
