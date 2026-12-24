# TimeBlock — `.tmb` Format

S3-native single-file immutable block format for OpenTelemetry metrics, with Arrow `RecordBatch`
streaming. This repo contains the format crate (`tmb-core`) and format-level benchmarks
(`tmb-bench`). The server lives in [timeblock-galaxy](https://github.com/saucissonlibre/timeblock-galaxy).

## Crates

| Crate | What it is |
|---|---|
| `crates/tmb-core` | `.tmb` v4 format: codecs (`GorillaDoD` timestamps, `GorillaXor` values, histogram/exp-histogram chunk codecs), index blocks, S3 reader/writer, `CountingObjectStore`. No DataFusion/Parquet dependency. Published to crates.io. |
| `crates/tmb-bench` | Format-level benchmarks: size comparison vs Parquet, label-filtered series scans. |

## `.tmb` v4 format

One immutable S3 object per time-bounded block:

- Fixed 64-byte EOF footer + zstd `TailMeta` loaded in one suffix GET (0 HEAD requests).
- Per-attribute `[inv][dict][fwd]` column blocks (Roaring postings, mini-blocked for high cardinality)
  for true attribute pruning; all three OTel scopes (`Resource` `r_*`, `Scope` `s_*`,
  `DataPoint` `p_*`) are preserved without key collision.
- Series sorted by `(metric_name, canonical attrs, timestamp_ns)`; chunks of up to 1024 samples for
  univariate metrics (`GorillaDoD` + `GorillaXor` or decimal scaling) and up to 256 for histograms
  (`0x12` explicit buckets, `0x13` exponential buckets), with CRC32C-checked zstd chunk payloads and
  zstd columnar chunk-directory pages.
- Full metric metadata: `MetricKind` (`Gauge`, `Sum`, `Histogram`, `ExponentialHistogram`),
  `Temporality`, `is_monotonic`, `unit`, and deterministic `series_hash: u64`.

## Usage

```toml
[dependencies]
tmb-core = "0.1"
```

```rust
use tmb_core::{BlockBuilder, BlockReader, ReadOptions, Sample, SeriesDescriptor, ScanQuery};

// Write a block
let mut builder = BlockBuilder::new();
builder.add(&descriptor, &samples)?;
let bytes = builder.finish()?;

// Read it back (one suffix GET to open)
let reader = BlockReader::open(store, path, ReadOptions::default()).await?;
let batches = reader.scan(&ScanQuery::default()).await?;
```

## Benchmarks

```bash
# Size comparison: .tmb vs Parquet on the same synthetic dataset
cargo run --release -p tmb-bench -- size --series 100000 --samples 240

# Label-filtered series scans (eq, regex, exists)
cargo run --release -p tmb-bench -- scan --series 100000 --samples 240
```

## Build & test

```bash
./scripts/cargo.sh fmt --all -- --check
./scripts/cargo.sh clippy --workspace --all-targets -- -D warnings
./scripts/cargo.sh test --workspace
```

`scripts/cargo.sh` uses native `cargo` when present, else rootless podman
(`rust:1-bookworm` + clippy/rustfmt). See the design specification for the byte-level format.
