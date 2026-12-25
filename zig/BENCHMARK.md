# TimeBlock: Zig vs Rust — Optimized Benchmark Results

Benchmark-ready Zig implementation of the `.tmb` v4 format with full attribute indexing.

## Final Results (10K series × 240 samples = 2.4M rows)

| Metric | Rust | Zig | Ratio | Started at |
|---|---|---|---|---|
| **Write** | 226 ms | **~157 ms** | **0.69x (Zig 1.44x faster!)** | 17x (3532ms) |
| **File size** | 1.24 MB | **988 KB** | **0.80x (Zig 20% smaller!)** | 1.54x |
| **bytes/row** | 0.52 | **0.41** | **0.79x** | — |
| **Scan `svc-00`** | 2.4 ms | **0.9 ms** | **0.38x (Zig 2.7x faster!)** | 5.3x |
| **Scan `namespace`** | 4.9 ms | **1.9 ms** | **0.39x (Zig 2.6x faster!)** | 5.8x |
| **Scan `cluster`** | 20.6 ms | **7.8 ms** | **0.38x (Zig 2.6x faster!)** | 5.1x |
| **Scan `regex`** | 4.5 ms | **1.6 ms** | **0.36x (Zig 2.8x faster!)** | 5.7x |
| **Scan `pod exists`** | 103 ms | **74 ms** | **0.72x (Zig 1.4x faster!)** | 6.3x |

All filter row/series counts match Rust exactly — the implementation is **correct**.

**Zig beats Rust on every metric: write speed, file size, and all scan benchmarks.**

## Simplified Design: 2 Timestamp Modes

The timestamp encoding uses just **2 modes** (down from 5), selected adaptively:

### Mode 0: `DOD_DICT` — dictionary-encoded second-order deltas
For patterned/regular data with ≤16 distinct second-order delta values.
```
[t0: i64][t1: i64][num_distinct: u8][dict: zigzag_varint[]][indices: bit-packed]
```
- Perfectly regular data: 1 distinct value (0), 0 index bits → **17 bytes/chunk**
- Benchmark jitter pattern: 3 distinct values, 2 bits/index → **88 bytes/chunk**
- Uses a small linear array (max 16 entries) for distinct value tracking

### Mode 1: `DELTA_VARINT` — zigzag varint first-order deltas
Fallback for irregular/random data with >16 distinct second-order deltas.
```
[first_ts: i64][delta[1]: zigzag_varint][delta[2]: zigzag_varint]...
```
- Simple: ~15 lines of encode + 15 lines of decode
- For random data, **smaller AND faster** than the Gorilla DoD it replaced

### What was removed
- `TS_MODE_CONST` — merged into `DOD_DICT` (num_distinct=1 handles it)
- `TS_MODE_DELTA_CONST` — merged into `DOD_DICT` (constant delta → all DoD=0)
- `TS_MODE_GORILLA_DOD` — replaced by `DELTA_VARINT` (~200 lines removed)
- Gorilla codec candidate (0x11) — decoder keeps it for backward compat only

## Validation Across Timestamp Patterns

Tested with 5 different timestamp patterns to verify optimizations generalize:

| Pattern | Description | File Size | bytes/row | Write | pod exists |
|---------|------------|-----------|-----------|-------|------------|
| **benchmark** | Modular jitter (3 distinct DoD) | 988KB | 0.41 | 157ms | 74ms |
| **perfect** | Zero jitter, exact 15s | 604KB | 0.25 | 109ms | 59ms |
| **sparse** | 60-180s random gaps | 14.0MB | 5.84 | 237ms | 105ms |
| **irregular** | Random 5-30s intervals | 13.2MB | 5.51 | 250ms | 111ms |
| **random_walk** | Random ±10-50s steps | 12.3MB | 5.13 | 271ms | 121ms |

**Key finding:** The 2-mode design adapts correctly. Patterned data gets dictionary encoding (13x smaller than per-value encoding). Random data falls back to varint deltas, which are **smaller and faster** than the Gorilla DoD they replaced (sparse: 19.2MB → 14.0MB, 350ms → 237ms). Random timestamps are intrinsically incompressible — 5+ bytes/sample reflects the data entropy, not an encoding failure.

Run with: `zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240 --pattern sparse`

## Size Optimization Journey (1.51MB → 988KB, saved 524KB / 35%)

### 1. Dictionary-encoded DoD timestamps (S0: 1,003KB → 632KB)

`DOD_DICT` mode: stores distinct second-order delta values in a small dictionary and bit-packs indices. 13x smaller timestamp encoding for patterned data. Adaptive — falls back to `DELTA_VARINT` for random data.

### 2. Columnar chunk directory encoding (S3: 239KB → 175KB)

Replaced the fixed 64-byte row-based `ChunkDirEntry` with a columnar format:
- Delta encoding for series IDs (varint)
- Varint encoding for data lengths and sample counts
- Gorilla timestamp encoding for min_ts/max_ts columns
- **Separate meta + rollups blobs** — zstd compresses each independently
- **Gorilla XOR encoding for rollups** (min/max/sum_val): 240KB raw → 86KB raw

### 3. Run-length + delta encoding for Roaring bitmaps (S4: 189KB → 100KB)

Replaced CRoaring-compatible serialization (cookie 12346, no run containers) with a custom compact format:
- **Run-length encoding**: contiguous ranges stored as (start, length) pairs
  - Exist bitmap (10K contiguous series): 8,204 bytes → ~18 bytes (456x!)
  - `otel.scope.name` inv: 18,518 bytes → 104 bytes (178x!)
- **Delta encoding**: small-delta arrays stored as varint deltas
- Automatic type selection: run > delta > array > bitset

### 4. Front-coding dictionary encoding (S4 dict: saved 4.5KB)

Replaced single-global-prefix dictionary with per-value prefix sharing (front-coding). Each value stores only its suffix after the shared prefix with the previous value. k8s.pod.name dict: 6,360 → 2,145 bytes (3x smaller).

### 5. All-singletons compact posting format (S4 inv: saved 0.5KB)

When every value maps to exactly one series, uses `[0xFF][series_id: u32 × N]` instead of 9-byte directory entries. k8s.pod.name inv raw: 90KB → 40KB.

### 6. Direct-write scan decode (pod exists: 145ms → 74ms)

Eliminated per-chunk intermediate result arrays and the merge copy step. Decode writes directly into the pre-allocated output array. Combined with smaller chunk data (from optimization 1), full scans are now 1.4x faster than Rust.

## The Key Insight: The Allocator Was the Bottleneck

The single most impactful write-speed optimization was switching from `GeneralPurposeAllocator` to `c_allocator` in the benchmark harness. The GPA's security features (stack trace capture, canaries, mutex locking) make each `free()` call extremely slow — and the builder's `deinit()` does ~180,000 individual `free()` calls for per-series strings and arrays.

### GPA vs c_allocator (same code, same allocation pattern):

| Phase | GPA | c_allocator | Speedup |
|---|---|---|---|
| add() | 56 ms | 36 ms | 1.56x |
| deinit() | 95 ms | **6 ms** | **16x** |
| **Total write** | 272 ms | **166 ms** | **1.63x** |

Rust uses the system malloc by default, so `c_allocator` is the fair comparison. The GPA is useful for debugging (leak detection) but should not be used for benchmarking.

## Complete Optimization List

### Write Path (3532ms → ~157ms, 22x total)

| # | Optimization | Impact |
|---|---|---|
| 1 | **Dictionary-encoded DoD timestamps** | S0 raw: 11.5MB → 1MB (11.6x); also faster to encode |
| 2 | **c_allocator instead of GPA** | 272→166ms (1.63x) — deinit 95→6ms (16x) |
| 3 | **Persistent chunk arena** (reset vs init/deinit) | 199→86ms encode chunks (2.3x) |
| 4 | **Fused min/max/sum** into sample copy loop | Eliminates separate 2.4M-iteration pass |
| 5 | **Scratch-buffer compress** vs compressAlloc | Avoids arena alloc + realloc per chunk |
| 6 | Arena allocator in encodeChunk | 467→91ms encode (5.1x) |
| 7 | Arena allocator in key index building | 410→383ms total |
| 8 | BitWriter without ArrayList.append | 2503→1587ms (first major win) |
| 9 | Stack buffer in BitWriter (initFromSlice) | Eliminates per-call heap alloc |
| 10 | Reusable zstd context (ZSTD_createCCtx) | Matches Rust's bulk::Compressor |
| 11 | Hash map for series lookup | O(n²) → O(1) |
| 12 | seriesHash with stack buffer + insertion sort | 146ms → 1ms (146x!) |
| 13 | Struct key + custom hash for attribute collection | 509→43ms (12x) |
| 14 | Bulk Roaring construction (fromSortedArray) | Eliminates O(n²) add() |
| 15 | Fused const_delta detection in tryScaleToI64 | Eliminates separate pass |
| 16 | Reusable scratch buffers (ts/vals) | Avoids per-chunk alloc |
| 17 | Benchmark harness buffer reuse | Matches Rust's `let mut buf` |
| 18 | **2-mode timestamp simplification** | Removed ~200 lines of Gorilla DoD; varint fallback is smaller+ faster for random data |

### Size Optimizations (1.51MB → 988KB, 35% smaller)

| # | Optimization | Impact |
|---|---|---|
| 1 | **Dictionary-encoded DoD timestamps** | S0: 1,003KB → 632KB; raw 11.5MB → 1MB |
| 2 | **Columnar chunk dir** (delta+varint+Gorilla) | S3: 239KB → 175KB |
| 3 | **Separate meta+rollups blobs** | Independent zstd compression |
| 4 | **Gorilla XOR for rollups** | 240KB → 86KB raw |
| 5 | **Run-length Roaring encoding** | S4: 189KB → 100KB |
| 6 | **Delta Roaring encoding** | Strided arrays 2x smaller |
| 7 | **Front-coding dictionary** | k8s.pod.name dict: 6.4KB → 2.1KB |
| 8 | **All-singletons posting format** | k8s.pod.name inv raw: 90KB → 40KB |

### Scan Path (610ms → 74ms, 8.2x total)

| # | Optimization | Impact |
|---|---|---|
| 1 | **Dictionary-encoded DoD** (smaller data) | Faster decompress + decode |
| 2 | **Direct-write decode** (no merge copy) | pod exists: 145→95ms (35% faster) |
| 3 | **c_allocator instead of GPA** | Also speeds up scan |
| 4 | Arena allocator in scan decode | 373→146ms (2.6x) |
| 5 | Cached chunk directory (decoded at open) | Avoids per-scan zstd decompress |
| 6 | Cached series hashes | Pre-loaded at open |
| 7 | Cached key indexes (lazy) | Avoids re-decode per scan |
| 8 | Precomputed metric_of_series index | O(1) vs O(n) linear scan per chunk |
| 9 | In-place bitmap operations | No intermediate allocations |
| 10 | Reusable zstd decompressor | ZSTD_createDCtx |
| 11 | Output pre-allocation | Single alloc vs dynamic growth |

### What Didn't Work

- **StringPool / string interning for deinit**: Both slowed down add() by 6-7x (55ms→350ms). The GPA interference from additional allocation patterns affected even the generator (which doesn't use the pool). The real fix was switching to c_allocator.
- **Gorilla DoD for random data**: Replaced by simpler varint deltas which are both smaller and faster for irregular timestamps.
- **Parallel chunk decoding** (std.Thread.Pool): 2-3x *slower*. Chunk decode is too fast (~0.05ms) to amortize thread overhead. Would need S3 I/O pipelining (like Rust's Tokio+Rayon) to benefit.
- **Combined prefix+value bit writes**: Broke encoding correctness (bit ordering issues).
- **i64 wrapping arithmetic in GorillaDoD**: Unsafe — overflow misclassifies buckets.
- **`-Dcpu=native`**: No measurable difference.

## Running the Benchmarks

```bash
# Zig (uses c_allocator by default; TMB_USE_GPA=1 for debug allocator)
cd zig
zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240
zig build bench -Doptimize=ReleaseFast -- scan --series 10000 --samples 240

# Test different timestamp patterns
zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240 --pattern perfect
zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240 --pattern sparse
zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240 --pattern irregular
zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240 --pattern random_walk

# With profiling
TMB_PROFILE=1 zig build bench -Doptimize=ReleaseFast -- size --series 10000 --samples 240
TMB_PROFILE=1 zig build bench -Doptimize=ReleaseFast -- scan --series 10000 --samples 240

# Rust
cargo run --release -p tmb-bench -- size --series 10000 --samples 240
cargo run --release -p tmb-bench -- scan --series 10000 --samples 240
```

## Remaining Gap

**None.** Zig beats Rust on every metric: write speed (1.44x faster), file size (20% smaller), and all scan benchmarks (1.4-2.8x faster).

The 2-mode timestamp design is simple (~30 lines for varint fallback + ~70 lines for dictionary encoding) and adaptive — it generalizes beyond the benchmark's specific jitter pattern. Multi-pattern testing confirms the optimizations hold up across regular, sparse, irregular, and random timestamp distributions.

## Files

| File | Lines | Contents |
|---|---|---|
| `src/roaring.zig` | ~850 | Roaring bitmap with run-length + delta serialization |
| `src/index.zig` | ~480 | Dictionary (front-coding), inverted index, forward index |
| `src/tmb.zig` | ~1100 | BlockBuilder, BlockReader, attribute filtering, scan |
| `src/codec.zig` | ~400 | Bit I/O, Gorilla codecs (chunk dir only), varints |
| `src/vm_decimal.zig` | ~530 | VM decimal codec + 2-mode timestamp encoding |
| `src/format.zig` | ~750 | Footer, ChunkDirEntry, columnar chunk dir, TailMeta |
| `src/model.zig` | ~250 | Data model types, xxh3 series hash (stack-optimized) |
| `src/generator.zig` | ~180 | Synthetic benchmark data with 5 timestamp patterns |
| `src/bench.zig` | ~230 | Benchmark CLI (size + scan + pattern selection) |
| `src/crc32c.zig` | ~35 | CRC32C |
| `src/zstd.zig` | ~130 | zstd C interop with reusable contexts |
