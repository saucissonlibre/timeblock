//! Prometheus TSDB block size model.
//!
//! Models a Prometheus TSDB 2h block on disk (the format Thanos/Mimir upload to S3):
//!
//! ```text
//! <block>/
//! ├── meta.json          # small JSON metadata
//! ├── index              # symbols + series + label indices + postings
//! ├── chunks/000001      # Gorilla XOR chunk data (120 samples/chunk)
//! └── tombstones         # empty for a fresh block
//! ```
//!
//! Chunk payloads use the same Gorilla DoD (timestamps) + Gorilla XOR (values)
//! encodings as `tmb-core`'s codecs, so chunk sizes are measured, not guessed.
//! The index size is modelled from the Prometheus index format specification:
//! symdb string table, per-series label refs + chunk metas, label index, postings.

use std::collections::{BTreeMap, BTreeSet};

use tmb_core::codec::{encode_timestamps, encode_values, put_varint, put_varint64};
use tmb_core::Sample;

use crate::k8s_generator;

/// Prometheus default: samples per chunk (block chunk range / scrape interval).
pub const PROMETHEUS_CHUNK_SAMPLES: usize = 120;

pub struct TsdbStats {
    pub chunk_bytes: u64,
    pub index_bytes: u64,
    pub meta_bytes: u64,
    pub total_bytes: u64,
    pub num_chunks: u64,
}

/// Compute the on-disk size of a Prometheus TSDB block for the given dataset.
pub fn model_tsdb_block(cfg: &k8s_generator::K8sConfig) -> TsdbStats {
    let total = cfg.series;
    let n_samples = cfg.samples_per_series;

    // ---- Chunk data (measured with the same Gorilla codecs Prometheus uses) ----
    let mut chunk_bytes: u64 = 0;
    let mut num_chunks: u64 = 0;
    let mut buf = Vec::new();
    let mut ts_buf: Vec<i64> = Vec::new();
    let mut val_buf: Vec<f64> = Vec::new();

    for i in 0..total as u64 {
        k8s_generator::samples(i, n_samples, total, &mut buf);
        let chunks: Vec<&[Sample]> = buf.chunks(PROMETHEUS_CHUNK_SAMPLES).collect();
        for chunk in chunks {
            ts_buf.clear();
            val_buf.clear();
            for s in chunk {
                ts_buf.push(s.timestamp_ns / 1_000_000); // Prometheus uses milliseconds
                val_buf.push(s.value);
            }
            let ts_enc = encode_timestamps(&ts_buf);
            let val_enc = encode_values(&val_buf);
            // Chunk format: [1 byte encoding][2 bytes len][payload]
            // Prometheus XOR chunk header is 4 bytes + payload.
            chunk_bytes += 4 + (ts_enc.len() + val_enc.len()) as u64;
            num_chunks += 1;
        }
    }

    // ---- Index (modelled from the Prometheus index format) ----
    let index_bytes = model_index(cfg);

    // ---- meta.json ----
    // Typical meta.json for a 2h block: ~500-800 bytes. Use 600 as a representative value.
    let meta_bytes: u64 = 600;

    TsdbStats { chunk_bytes, index_bytes, meta_bytes, total_bytes: chunk_bytes + index_bytes + meta_bytes, num_chunks }
}

/// Model the Prometheus TSDB index size.
///
/// Index layout (simplified but faithful to the format):
/// ```text
/// [symbols table]     # all unique strings, varint-len-prefixed, delta-encoded offsets
/// [series section]    # per series: label count + (name_off, value_off) pairs + chunk metas
/// [label index]       # per label name: values + postings offsets
/// [postings]          # per label value: delta-encoded series ID list
/// [label offset table]
/// [postings offset table]
/// """
fn model_index(cfg: &k8s_generator::K8sConfig) -> u64 {
    let total = cfg.series;
    let n_samples = cfg.samples_per_series;

    // Collect all unique strings (symbols table) and per-series label refs.
    let mut symbols: BTreeSet<String> = BTreeSet::new();
    let mut series_labels: Vec<Vec<(String, String)>> = Vec::with_capacity(total);
    let mut metric_names: BTreeSet<String> = BTreeSet::new();

    for i in 0..total as u64 {
        let desc = k8s_generator::descriptor(i, total);
        metric_names.insert(desc.metric_name.clone());
        symbols.insert(desc.metric_name.clone());
        symbols.insert("__name__".to_string());
        let mut labels: Vec<(String, String)> = vec![("__name__".into(), desc.metric_name.clone())];
        for (k, v) in &desc.attrs {
            let key_str = format!("{}_{}", scope_prefix(k.scope), k.name);
            symbols.insert(key_str.clone());
            symbols.insert(v.clone());
            labels.push((key_str, v.clone()));
        }
        series_labels.push(labels);
    }

    // ---- Symbols table ----
    // Format: [count: varint][len: varint][bytes]... for each string in sorted order.
    let symbols_bytes: u64 = {
        let mut buf: Vec<u8> = Vec::new();
        put_varint(&mut buf, symbols.len() as u32);
        for s in &symbols {
            put_varint(&mut buf, s.len() as u32);
            buf.extend_from_slice(s.as_bytes());
        }
        buf.len() as u64
    };

    // Build symbol -> offset map for varint-encoded references.
    let symbol_list: Vec<&String> = symbols.iter().collect();
    let symbol_offsets: BTreeMap<&str, u32> =
        symbol_list.iter().enumerate().map(|(idx, s)| (s.as_str(), idx as u32)).collect();

    // ---- Series section ----
    // Per series: [label_count: varint][(name_off: varint, value_off: varint)]...
    //             [chunk_count: varint][(min_time: varint delta, max_time: varint delta, ref: varint)]...
    let chunks_per_series = n_samples.div_ceil(PROMETHEUS_CHUNK_SAMPLES) as u32;
    let series_bytes: u64 = {
        let mut buf: Vec<u8> = Vec::new();
        for labels in &series_labels {
            put_varint(&mut buf, labels.len() as u32);
            for (name, value) in labels {
                put_varint(&mut buf, symbol_offsets[name.as_str()]);
                put_varint(&mut buf, symbol_offsets[value.as_str()]);
            }
            put_varint(&mut buf, chunks_per_series);
            for c in 0..chunks_per_series {
                if c == 0 {
                    put_varint64(&mut buf, 1_767_225_600_000u64); // min_time (ms)
                    put_varint64(&mut buf, 1_767_225_600_000u64 + 1_800_000); // max_time
                    put_varint64(&mut buf, c as u64); // ref
                } else {
                    put_varint64(&mut buf, 1_800_000); // delta min_time
                    put_varint64(&mut buf, 1_800_000); // delta max_time
                    put_varint64(&mut buf, c as u64); // ref
                }
            }
        }
        buf.len() as u64
    };

    // ---- Label index section ----
    // For each unique label name: [name_off: varint][value_count: varint]
    //   for each value: [value_off: varint][postings_off: varint]
    let mut label_names: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for labels in &series_labels {
        for (name, value) in labels {
            label_names.entry(name.clone()).or_default().insert(value.clone());
        }
    }

    let (label_index_bytes, postings_bytes): (u64, u64) = {
        let mut li_buf: Vec<u8> = Vec::new();
        let mut post_buf: Vec<u8> = Vec::new();

        for (name, values) in &label_names {
            put_varint(&mut li_buf, symbol_offsets[name.as_str()]);
            put_varint(&mut li_buf, values.len() as u32);
            for value in values {
                put_varint(&mut li_buf, symbol_offsets[value.as_str()]);
                // postings offset: we don't know exact offsets without building,
                // so use a placeholder varint (4 bytes typical for large offsets)
                put_varint64(&mut post_buf, 0); // placeholder, size accounted below
                put_varint64(&mut li_buf, post_buf.len() as u64);

                // Postings: [count: varint][series IDs as delta-encoded varints]
                // Count series that have this label=value
                let matching: Vec<u32> = series_labels
                    .iter()
                    .enumerate()
                    .filter(|(_, ls)| ls.iter().any(|(n, v)| n == name && v == value))
                    .map(|(idx, _)| idx as u32)
                    .collect();
                put_varint(&mut post_buf, matching.len() as u32);
                let mut prev: u32 = 0;
                for sid in &matching {
                    put_varint(&mut post_buf, sid - prev);
                    prev = *sid;
                }
            }
        }
        (li_buf.len() as u64, post_buf.len() as u64)
    };

    // ---- Offset tables ----
    // Label offsets table: [count: varint][offset: varint] per label name
    // Postings offset table: similar
    let num_label_names = label_names.len() as u64;
    let offset_tables_bytes = num_label_names * 8 * 2; // rough: 8 bytes per entry, 2 tables

    symbols_bytes + series_bytes + label_index_bytes + postings_bytes + offset_tables_bytes
}

fn scope_prefix(scope: tmb_core::AttrScope) -> &'static str {
    match scope {
        tmb_core::AttrScope::Resource => "r",
        tmb_core::AttrScope::Scope => "s",
        tmb_core::AttrScope::DataPoint => "p",
    }
}

/// Model S3 HTTP requests for a Thanos-style TSDB block query on S3.
///
/// Thanos Store Gateway pattern for `series {service.name="svc-001"}`:
/// 1. GET meta.json (1 request, tiny)
/// 2. GET index (1 request, entire monolithic index — cached after first load)
/// 3. Label lookup in index (in-memory, no S3 requests)
/// 4. For each matching series: GET chunk range (1 range GET per chunk per series)
///
/// Returns (cold_requests, warm_requests, bytes_cold, bytes_warm).
pub fn model_tsdb_s3_requests(cfg: &k8s_generator::K8sConfig, matching_series: usize) -> (u64, u64, u64, u64) {
    let stats = model_tsdb_block(cfg);
    let chunks_per_series = cfg.samples_per_series.div_ceil(PROMETHEUS_CHUNK_SAMPLES) as u64;
    let matching_chunks = matching_series as u64 * chunks_per_series;

    // Cold: meta.json + full index + chunk range GETs
    let cold_requests = 1 + 1 + matching_chunks;
    let cold_bytes = stats.meta_bytes + stats.index_bytes + {
        // Approximate chunk bytes for matching series
        if cfg.series > 0 {
            stats.chunk_bytes * matching_series as u64 / cfg.series as u64
        } else {
            0
        }
    };

    // Warm (index cached): just chunk range GETs
    let warm_requests = matching_chunks;
    let warm_bytes = if cfg.series > 0 { stats.chunk_bytes * matching_series as u64 / cfg.series as u64 } else { 0 };

    (cold_requests, warm_requests, cold_bytes, warm_bytes)
}
