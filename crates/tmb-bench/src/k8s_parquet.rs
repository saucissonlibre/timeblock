//! Parquet baseline for the k8s dataset: wide layout, zstd + dictionary.
//! Mirrors the existing `parquet.rs` but uses `k8s_generator`.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

use arrow::array::{
    ArrayRef, DictionaryArray, Float64Array, RecordBatch, StringArray, TimestampNanosecondArray, UInt32Array,
    UInt64Array, UInt8Array,
};
use arrow::datatypes::{Schema, SchemaRef, UInt32Type};
use parquet::arrow::ArrowWriter;
use parquet::basic::{Compression, Encoding, ZstdLevel};
use parquet::file::properties::{EnabledStatistics, WriterProperties, WriterVersion};
use parquet::schema::types::ColumnPath;
use tmb_core::{attr_field, core_field, AttrKey, Sample};

use crate::k8s_generator::{self, K8sConfig};

const ROW_GROUP_ROWS: usize = 131_072;

pub struct SizeStats {
    pub bytes: u64,
}

fn collect_keys(cfg: &K8sConfig) -> (Vec<AttrKey>, Vec<BTreeSet<String>>, Vec<String>) {
    let mut values: BTreeMap<AttrKey, BTreeSet<String>> = BTreeMap::new();
    let mut metric_names: BTreeSet<String> = BTreeSet::new();
    for i in 0..cfg.series as u64 {
        let d = k8s_generator::descriptor(i, cfg.series);
        metric_names.insert(d.metric_name.clone());
        for (k, v) in d.attrs {
            values.entry(k).or_default().insert(v);
        }
    }
    let keys: Vec<AttrKey> = values.keys().cloned().collect();
    let dicts: Vec<BTreeSet<String>> = values.values().cloned().collect();
    let metrics: Vec<String> = metric_names.into_iter().collect();
    (keys, dicts, metrics)
}

pub fn write_parquet(cfg: &K8sConfig, path: &std::path::Path) -> Result<SizeStats, Box<dyn std::error::Error>> {
    let (keys, dicts, metric_names) = collect_keys(cfg);

    let schema: SchemaRef =
        Arc::new(Schema::new((0..6).map(core_field).chain(keys.iter().map(attr_field)).collect::<Vec<_>>()));

    let dict_arrays: Vec<ArrayRef> =
        dicts.iter().map(|s| Arc::new(StringArray::from_iter_values(s)) as ArrayRef).collect();
    let dict_ids: Vec<HashMap<&str, u32>> =
        dicts.iter().map(|s| s.iter().enumerate().map(|(i, v)| (v.as_str(), i as u32)).collect()).collect();
    let key_idx: HashMap<AttrKey, usize> = keys.iter().cloned().enumerate().map(|(i, k)| (k, i)).collect();
    let metric_dict: ArrayRef = Arc::new(StringArray::from_iter_values(&metric_names));

    let props = WriterProperties::builder()
        .set_writer_version(WriterVersion::PARQUET_2_0)
        .set_compression(Compression::ZSTD(ZstdLevel::try_new(3)?))
        .set_max_row_group_row_count(Some(ROW_GROUP_ROWS))
        .set_statistics_enabled(EnabledStatistics::Page)
        .set_dictionary_enabled(true)
        .set_column_dictionary_enabled(ColumnPath::from("timestamp_ns"), false)
        .set_column_encoding(ColumnPath::from("timestamp_ns"), Encoding::DELTA_BINARY_PACKED)
        .set_column_dictionary_enabled(ColumnPath::from("value"), false)
        .set_column_encoding(ColumnPath::from("value"), Encoding::BYTE_STREAM_SPLIT)
        .build();

    let file = std::fs::File::create(path)?;
    let mut writer = ArrowWriter::try_new(file, schema.clone(), Some(props))?;

    let mut batch: Vec<SeriesRow> = Vec::with_capacity(ROW_GROUP_ROWS);
    let mut samples: Vec<Sample> = Vec::new();

    for i in 0..cfg.series as u64 {
        let d = k8s_generator::descriptor(i, cfg.series);
        k8s_generator::samples(i, cfg.samples_per_series, cfg.series, &mut samples);
        let metric_id = metric_names.binary_search(&d.metric_name).unwrap() as u32;
        let hash = d.series_hash();
        let attrs: Vec<(usize, u32)> =
            d.attrs.iter().map(|(k, v)| (key_idx[k], dict_ids[key_idx[k]][v.as_str()])).collect();
        for s in &samples {
            batch.push(SeriesRow {
                metric_id,
                hash,
                kind: d.kind as u8,
                temporality: d.temporality as u8,
                sample: *s,
                attrs: attrs.clone(),
            });
            if batch.len() == ROW_GROUP_ROWS {
                write_batch(&mut writer, &schema, &keys, &metric_dict, &dict_arrays, &mut batch)?;
            }
        }
    }
    if !batch.is_empty() {
        write_batch(&mut writer, &schema, &keys, &metric_dict, &dict_arrays, &mut batch)?;
    }
    writer.close()?;

    let bytes = std::fs::metadata(path)?.len();
    std::fs::remove_file(path)?;
    Ok(SizeStats { bytes })
}

struct SeriesRow {
    metric_id: u32,
    hash: u64,
    kind: u8,
    temporality: u8,
    sample: Sample,
    attrs: Vec<(usize, u32)>,
}

fn write_batch(
    writer: &mut ArrowWriter<std::fs::File>,
    schema: &SchemaRef,
    keys: &[AttrKey],
    metric_dict: &ArrayRef,
    dict_arrays: &[ArrayRef],
    rows: &mut Vec<SeriesRow>,
) -> Result<(), Box<dyn std::error::Error>> {
    let n = rows.len();
    let mut metric: Vec<u32> = Vec::with_capacity(n);
    let mut kind: Vec<u8> = Vec::with_capacity(n);
    let mut temporality: Vec<u8> = Vec::with_capacity(n);
    let mut hash: Vec<u64> = Vec::with_capacity(n);
    let mut ts: Vec<i64> = Vec::with_capacity(n);
    let mut val: Vec<f64> = Vec::with_capacity(n);
    let mut cols: Vec<Vec<Option<u32>>> = vec![Vec::with_capacity(n); keys.len()];

    for r in rows.iter() {
        metric.push(r.metric_id);
        kind.push(r.kind);
        temporality.push(r.temporality);
        hash.push(r.hash);
        ts.push(r.sample.timestamp_ns);
        val.push(r.sample.value);
        for c in cols.iter_mut() {
            c.push(None);
        }
        for &(ki, vid) in &r.attrs {
            let last = cols[ki].len() - 1;
            cols[ki][last] = Some(vid);
        }
    }

    let mut arrays: Vec<ArrayRef> = vec![
        Arc::new(DictionaryArray::<UInt32Type>::try_new(UInt32Array::from(metric), metric_dict.clone())?),
        Arc::new(UInt8Array::from(kind)),
        Arc::new(UInt8Array::from(temporality)),
        Arc::new(UInt64Array::from(hash)),
        Arc::new(TimestampNanosecondArray::from(ts)),
        Arc::new(Float64Array::from(val)),
    ];
    for (c, d) in cols.iter().zip(dict_arrays) {
        let k = UInt32Array::from(c.iter().map(|x| x.unwrap_or(0)).collect::<Vec<_>>());
        arrays.push(Arc::new(DictionaryArray::<UInt32Type>::try_new(k, d.clone())?));
    }

    let batch = RecordBatch::try_new(schema.clone(), arrays)?;
    writer.write(&batch)?;
    rows.clear();
    Ok(())
}
