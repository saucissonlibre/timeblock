//! Spike: measure zstd dictionary benefit for .tmb chunk compression.
//!
//! Compares three compression strategies on the same encoded chunk data:
//! 1. **Per-chunk zstd** (current): each chunk independently compressed
//! 2. **Dictionary zstd**: train a dictionary on all chunk data, compress each
//!    chunk with the dictionary (dictionary stored once in footer, cached on read)
//! 3. **Cross-chunk zstd** (Parquet-style): concatenate all chunks, compress as
//!    one stream (best ratio, but requires reading the full stream to decompress)
//!
//! This measures the size benefit without modifying the .tmb format.

use std::time::Instant;

use tmb_core::codec::encode_univariate_candidates;

use crate::k8s_generator;

/// Encode all series' samples into raw (uncompressed) chunk payloads.
/// Returns (codec_id, raw_bytes) for each chunk.
fn encode_all_chunks(series: usize, samples: usize) -> Vec<(u8, Vec<u8>)> {
    let mut chunks = Vec::with_capacity(series);
    let mut sample_buf = Vec::with_capacity(samples);

    for i in 0..series {
        k8s_generator::samples(i as u64, samples, series, &mut sample_buf);

        let ts: Vec<i64> = sample_buf.iter().map(|s| s.timestamp_ms).collect();
        let vals: Vec<f64> = sample_buf.iter().map(|s| s.value).collect();

        // Pick the best codec candidate (smallest raw payload).
        let candidates = encode_univariate_candidates(&ts, &vals);
        let (codec, raw) = candidates.into_iter().min_by_key(|(_, raw)| raw.len()).unwrap();
        chunks.push((codec, raw));
    }
    chunks
}

pub fn cmd_dict(series: usize, samples: usize) {
    let total_rows = series * samples;
    println!("=== zstd Dictionary Spike ===");
    println!("dataset: {series} series x {samples} samples = {total_rows} rows");
    println!("timestamps: milliseconds (Prometheus/Cortex convention)");
    println!();

    // Encode all chunks (raw, uncompressed).
    let t = Instant::now();
    let chunks = encode_all_chunks(series, samples);
    let encode_ms = t.elapsed().as_millis();
    let raw_total: usize = chunks.iter().map(|(_, raw)| raw.len()).sum();
    println!("encoded {} chunks in {encode_ms} ms, raw total: {}", chunks.len(), crate::fmt_bytes(raw_total as u64));
    println!();

    // --- Strategy 1: Per-chunk zstd (current .tmb approach) ---
    let t = Instant::now();
    let per_chunk_total: usize =
        chunks.iter().map(|(_, raw)| zstd::bulk::compress(raw, 3).map(|z| z.len()).unwrap_or(raw.len())).sum();
    let per_chunk_ms = t.elapsed().as_millis();

    println!("--- Strategy 1: Per-chunk zstd (current) ---");
    println!("  compressed total: {}  ({} ms)", crate::fmt_bytes(per_chunk_total as u64), per_chunk_ms);
    println!("  bytes/row: {:.2}", per_chunk_total as f64 / total_rows as f64);
    println!("  requests per chunk read: 1 (chunk is independently accessible)");
    println!();

    // --- Strategy 2: Dictionary zstd ---
    let t = Instant::now();
    // Train dictionary on a sample of chunk data (up to 256 KB of samples).
    let sample_data: Vec<&[u8]> = chunks.iter().map(|(_, raw)| raw.as_slice()).collect();
    let dict_size = 110 * 1024; // 110 KB dictionary
    let dictionary = zstd::dict::from_samples(&sample_data, dict_size).unwrap_or_else(|_| Vec::new());
    let train_ms = t.elapsed().as_millis();

    let mut dict_chunk_total: usize = 0;
    if dictionary.is_empty() {
        println!("--- Strategy 2: Dictionary zstd ---");
        println!("  dictionary training failed, skipping");
        println!();
    } else {
        let t = Instant::now();
        dict_chunk_total = chunks
            .iter()
            .map(|(_, raw)| {
                zstd::bulk::Compressor::with_dictionary(3, &dictionary)
                    .and_then(|mut c| c.compress(raw))
                    .map(|z| z.len())
                    .unwrap_or(raw.len())
            })
            .sum();
        let dict_compress_ms = t.elapsed().as_millis();

        let total_with_dict = dict_chunk_total + dictionary.len();
        println!("--- Strategy 2: Dictionary zstd ---");
        println!("  dictionary size: {}  (trained in {} ms)", crate::fmt_bytes(dictionary.len() as u64), train_ms);
        println!("  compressed chunks: {}  ({} ms)", crate::fmt_bytes(dict_chunk_total as u64), dict_compress_ms);
        println!("  total (dict + chunks): {}", crate::fmt_bytes(total_with_dict as u64));
        println!("  bytes/row: {:.2}", total_with_dict as f64 / total_rows as f64);
        println!("  vs per-chunk: {:.1}%", (1.0 - total_with_dict as f64 / per_chunk_total as f64) * 100.0);
        println!("  requests per chunk read: 1 (dict cached after first footer read)");
        println!();
    }

    // --- Strategy 3: Cross-chunk zstd (Parquet-style, for reference) ---
    let t = Instant::now();
    let mut all_data = Vec::with_capacity(raw_total);
    for (_, raw) in &chunks {
        all_data.extend_from_slice(raw);
    }
    let cross_chunk = zstd::bulk::compress(&all_data, 3).unwrap();
    let cross_ms = t.elapsed().as_millis();
    println!("--- Strategy 3: Cross-chunk zstd (Parquet-style reference) ---");
    println!("  compressed total: {}  ({} ms)", crate::fmt_bytes(cross_chunk.len() as u64), cross_ms);
    println!("  bytes/row: {:.2}", cross_chunk.len() as f64 / total_rows as f64);
    println!("  vs per-chunk: {:.1}%", (1.0 - cross_chunk.len() as f64 / per_chunk_total as f64) * 100.0);
    println!("  requests per chunk read: MUST read entire compressed stream");
    println!("  (this is the trade-off: best ratio, worst random access)");
    println!();

    // --- Summary ---
    println!("--- Summary ---");
    println!("{:40} {:>12} {:>10} {:>12}", "Strategy", "Size", "bytes/row", "Random access");
    println!("{}", "-".repeat(80));
    println!(
        "{:40} {:>12} {:>10.2} {:>12}",
        "1. Per-chunk (current)",
        crate::fmt_bytes(per_chunk_total as u64),
        per_chunk_total as f64 / total_rows as f64,
        "Excellent"
    );
    if !dictionary.is_empty() {
        let total_with_dict = dict_chunk_total + dictionary.len();
        println!(
            "{:40} {:>12} {:>10.2} {:>12}",
            "2. Dictionary zstd",
            crate::fmt_bytes(total_with_dict as u64),
            total_with_dict as f64 / total_rows as f64,
            "Excellent"
        );
    }
    println!(
        "{:40} {:>12} {:>10.2} {:>12}",
        "3. Cross-chunk (Parquet)",
        crate::fmt_bytes(cross_chunk.len() as u64),
        cross_chunk.len() as f64 / total_rows as f64,
        "Poor"
    );
}
