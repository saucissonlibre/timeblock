//! Cortex/Mimir-style Parquet layout (from the Cortex Parquet-based Storage
//! proposal, April 2025 — https://cortexmetrics.io/docs/proposals/parquet-storage/).
//!
//! Two files per block, unlike the naive single-wide-file layout:
//!
//! 1. **Labels file** — one row per *series* (not per sample). Columns are
//!    label names (`s_lbl_*`), plus `s_hash` and `s_col_indexes` bitmap.
//!    Rows sorted by `__name__` (metric name) so row-group min/max statistics
//!    enable skipping for metric-name queries. RLE_DICTIONARY + Zstd.
//!
//! 2. **Chunks file** — same row count and row-group order as the labels
//!    file. `s_data_{n}` columns hold Gorilla-encoded chunk bytes for each
//!    series' samples in time slice `n`. DeltaByteArray + Zstd.
//!
//! This mirrors how Cortex/Mimir plan to convert TSDB blocks to Parquet for
//! object-storage querying, and is a fundamentally different access pattern
//! from a sample-per-row wide table.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

use arrow::array::{ArrayRef, BinaryArray, DictionaryArray, Int64Array, StringArray, UInt32Array};
use arrow::datatypes::{DataType, Field, Schema, SchemaRef, UInt32Type};
use parquet::arrow::ArrowWriter;
use parquet::basic::{Compression, ZstdLevel};
use parquet::file::properties::{EnabledStatistics, WriterProperties, WriterVersion};
use tmb_core::codec::{encode_timestamps, encode_values};
use tmb_core::{AttrKey, AttrScope, Sample};

use crate::k8s_generator::{self, K8sConfig};

/// Number of time-slice chunk columns in the chunks file.
/// Cortex defaults to 3 for a 24h block; we use 1 for our 1h block.
pub const DATA_COLS_COUNT: usize = 1;

pub struct CortexParquetStats {
    pub labels_bytes: u64,
    pub chunks_bytes: u64,
    pub total_bytes: u64,
}

fn scope_prefix(scope: AttrScope) -> &'static str {
    match scope {
        AttrScope::Resource => "r_",
        AttrScope::Scope => "s_",
        AttrScope::DataPoint => "p_",
    }
}

/// Collect all distinct label keys across the dataset, sorted.
/// The `__name__` metric name column is always first (Cortex sorts by it).
fn collect_label_keys(cfg: &K8sConfig) -> Vec<AttrKey> {
    let mut keys = BTreeSet::new();
    for i in 0..cfg.series as u64 {
        for k in k8s_generator::descriptor(i, cfg.series).attrs.keys() {
            keys.insert(k.clone());
        }
    }
    keys.into_iter().collect()
}

/// Build the labels file schema: s_hash, s_col_indexes, __name__, then s_lbl_* per label key.
fn labels_schema(keys: &[AttrKey]) -> SchemaRef {
    let mut fields: Vec<Field> = vec![
        Field::new("s_hash", DataType::Int64, false),
        Field::new("s_col_indexes", DataType::Binary, false),
        Field::new("s_lbl___name__", DataType::Dictionary(Box::new(DataType::UInt32), Box::new(DataType::Utf8)), false),
    ];
    for key in keys {
        fields.push(Field::new(
            format!("s_lbl_{}{}", scope_prefix(key.scope), key.name),
            DataType::Dictionary(Box::new(DataType::UInt32), Box::new(DataType::Utf8)),
            true, // nullable: series may not have this label
        ));
    }
    Arc::new(Schema::new(fields))
}

/// Build the chunks file schema: s_hash + s_data_{n} binary columns.
fn chunks_schema() -> SchemaRef {
    let mut fields: Vec<Field> = vec![Field::new("s_hash", DataType::Int64, false)];
    for n in 0..DATA_COLS_COUNT {
        fields.push(Field::new(format!("s_data_{n}"), DataType::Binary, false));
    }
    Arc::new(Schema::new(fields))
}

fn writer_props() -> WriterProperties {
    WriterProperties::builder()
        .set_writer_version(WriterVersion::PARQUET_2_0)
        .set_compression(Compression::ZSTD(ZstdLevel::try_new(3).unwrap()))
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_dictionary_enabled(true)
        .build()
}

fn chunks_writer_props() -> WriterProperties {
    WriterProperties::builder()
        .set_writer_version(WriterVersion::PARQUET_2_0)
        .set_compression(Compression::ZSTD(ZstdLevel::try_new(3).unwrap()))
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_dictionary_enabled(false) // don't dictionary-encode binary chunk blobs
        .build()
}

/// Write the labels file: one row per series, sorted by metric name.
pub fn write_labels_file(cfg: &K8sConfig, path: &std::path::Path) -> Result<u64, Box<dyn std::error::Error>> {
    let keys = collect_label_keys(cfg);
    let schema = labels_schema(&keys);

    // Collect all series descriptors, then sort by metric name (Cortex sorts by __name__).
    let mut descriptors: Vec<_> = (0..cfg.series as u64).map(|i| k8s_generator::descriptor(i, cfg.series)).collect();
    descriptors.sort_by(|a, b| a.metric_name.cmp(&b.metric_name));

    // Build dictionary values for each label column.
    let mut label_values: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut metric_names = BTreeSet::new();
    for d in &descriptors {
        metric_names.insert(d.metric_name.clone());
        for (k, v) in &d.attrs {
            let col = format!("s_lbl_{}{}", scope_prefix(k.scope), k.name);
            label_values.entry(col).or_default().insert(v.clone());
        }
    }

    let metric_dict: ArrayRef = Arc::new(StringArray::from_iter_values(metric_names.iter()));
    let metric_ids: HashMap<&str, u32> = metric_names.iter().enumerate().map(|(i, v)| (v.as_str(), i as u32)).collect();

    let label_dicts: Vec<(String, ArrayRef, HashMap<&str, u32>)> = label_values
        .iter()
        .map(|(col, vals)| {
            let arr: ArrayRef = Arc::new(StringArray::from_iter_values(vals.iter()));
            let ids: HashMap<&str, u32> = vals.iter().enumerate().map(|(i, v)| (v.as_str(), i as u32)).collect();
            (col.clone(), arr, ids)
        })
        .collect();
    let label_dict_map: HashMap<&str, (&ArrayRef, &HashMap<&str, u32>)> =
        label_dicts.iter().map(|(c, a, m)| (c.as_str(), (a, m))).collect();

    let n = descriptors.len();
    let mut s_hash: Vec<i64> = Vec::with_capacity(n);
    let mut s_col_indexes: Vec<Vec<u8>> = Vec::with_capacity(n);
    let mut s_name: Vec<u32> = Vec::with_capacity(n);
    let mut label_cols: Vec<Vec<Option<u32>>> = (0..keys.len()).map(|_| Vec::with_capacity(n)).collect();

    for d in &descriptors {
        s_hash.push(d.series_hash() as i64);
        // Bitmap of which label columns are present for this series.
        let mut bitmap = vec![0u8; keys.len().div_ceil(8)];
        for (ki, key) in keys.iter().enumerate() {
            if d.attrs.contains_key(key) {
                bitmap[ki / 8] |= 1 << (ki % 8);
            }
        }
        s_col_indexes.push(bitmap);
        s_name.push(metric_ids[d.metric_name.as_str()]);
        for (ki, key) in keys.iter().enumerate() {
            let col_name = format!("s_lbl_{}{}", scope_prefix(key.scope), key.name);
            match d.attrs.get(key) {
                Some(v) => {
                    let (_, ids) = label_dict_map[col_name.as_str()];
                    label_cols[ki].push(Some(ids[v.as_str()]));
                }
                None => label_cols[ki].push(None),
            }
        }
    }

    let file = std::fs::File::create(path)?;
    let mut writer = ArrowWriter::try_new(file, schema.clone(), Some(writer_props()))?;

    let mut arrays: Vec<ArrayRef> = vec![
        Arc::new(Int64Array::from(s_hash)),
        Arc::new(BinaryArray::from_iter_values(s_col_indexes.iter().map(|b| b.as_slice()))),
        Arc::new(DictionaryArray::<UInt32Type>::try_new(UInt32Array::from(s_name), metric_dict)?),
    ];
    for (ki, key) in keys.iter().enumerate() {
        let col_name = format!("s_lbl_{}{}", scope_prefix(key.scope), key.name);
        let (dict_arr, _) = label_dict_map[col_name.as_str()];
        let keys_arr = UInt32Array::from(label_cols[ki].clone());
        arrays.push(Arc::new(DictionaryArray::<UInt32Type>::try_new(keys_arr, dict_arr.clone())?));
    }

    let batch = arrow::array::RecordBatch::try_new(schema, arrays)?;
    writer.write(&batch)?;
    writer.close()?;

    let bytes = std::fs::metadata(path)?.len();
    std::fs::remove_file(path)?;
    Ok(bytes)
}

/// Write the chunks file: one row per series (same order as labels file),
/// with Gorilla-encoded chunk bytes in s_data_{n} columns.
pub fn write_chunks_file(cfg: &K8sConfig, path: &std::path::Path) -> Result<u64, Box<dyn std::error::Error>> {
    let schema = chunks_schema();

    // Same sort order as the labels file: by metric name.
    // Store the original index alongside for sample generation.
    let mut indexed: Vec<(u64, _)> =
        (0..cfg.series as u64).map(|i| (i, k8s_generator::descriptor(i, cfg.series))).collect();
    indexed.sort_by(|a, b| a.1.metric_name.cmp(&b.1.metric_name));

    let n = indexed.len();
    let mut s_hash: Vec<i64> = Vec::with_capacity(n);
    let mut data_cols: Vec<Vec<Vec<u8>>> = (0..DATA_COLS_COUNT).map(|_| Vec::with_capacity(n)).collect();

    let mut samples: Vec<Sample> = Vec::new();
    let mut ts_buf: Vec<i64> = Vec::new();
    let mut val_buf: Vec<f64> = Vec::new();

    let samples_per_col = cfg.samples_per_series.div_ceil(DATA_COLS_COUNT);

    for (orig_i, d) in &indexed {
        s_hash.push(d.series_hash() as i64);
        k8s_generator::samples(*orig_i, cfg.samples_per_series, cfg.series, &mut samples);

        for (col_idx, col) in data_cols.iter_mut().enumerate() {
            let start = col_idx * samples_per_col;
            let end = (start + samples_per_col).min(samples.len());
            if start >= end {
                col.push(Vec::new());
                continue;
            }
            ts_buf.clear();
            val_buf.clear();
            for s in &samples[start..end] {
                // Prometheus uses millisecond timestamps.
                ts_buf.push(s.timestamp_ns / 1_000_000);
                val_buf.push(s.value);
            }
            let ts_enc = encode_timestamps(&ts_buf);
            let val_enc = encode_values(&val_buf);
            // Chunk format: [4-byte header][ts_bytes][val_bytes]
            let mut chunk = Vec::with_capacity(4 + ts_enc.len() + val_enc.len());
            chunk.extend_from_slice(&(ts_enc.len() as u32).to_le_bytes());
            chunk.extend_from_slice(&ts_enc);
            chunk.extend_from_slice(&val_enc);
            col.push(chunk);
        }
    }

    let file = std::fs::File::create(path)?;
    let mut writer = ArrowWriter::try_new(file, schema.clone(), Some(chunks_writer_props()))?;

    let mut arrays: Vec<ArrayRef> = vec![Arc::new(Int64Array::from(s_hash))];
    for col in &data_cols {
        arrays.push(Arc::new(BinaryArray::from_iter_values(col.iter().map(|c| c.as_slice()))));
    }

    let batch = arrow::array::RecordBatch::try_new(schema, arrays)?;
    writer.write(&batch)?;
    writer.close()?;

    let bytes = std::fs::metadata(path)?.len();
    std::fs::remove_file(path)?;
    Ok(bytes)
}

/// Write both Cortex-style Parquet files and return combined stats.
pub fn write_cortex_parquet(cfg: &K8sConfig) -> Result<CortexParquetStats, Box<dyn std::error::Error>> {
    let tmp = std::env::temp_dir();
    let labels_path = tmp.join("tmb-bench-cortex-labels.parquet");
    let chunks_path = tmp.join("tmb-bench-cortex-chunks.parquet");

    let labels_bytes = write_labels_file(cfg, &labels_path)?;
    let chunks_bytes = write_chunks_file(cfg, &chunks_path)?;

    Ok(CortexParquetStats { labels_bytes, chunks_bytes, total_bytes: labels_bytes + chunks_bytes })
}
