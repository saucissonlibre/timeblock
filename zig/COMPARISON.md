# TimeBlock: Zig vs Rust — A Comparison

This document compares the original Rust implementation of the `.tmb` format with a Zig port, covering what was ported, what was simplified, and the key differences between the two languages for this kind of systems work.

## What Was Ported

The Zig implementation (`zig/`) is a **functional but simplified** port covering the core read/write path for univariate metrics:

| Component | Rust (original) | Zig (port) | Status |
|---|---|---|---|
| CRC32C | `crc32c` crate | Pure Zig (`crc32c.zig`) | ✅ Full |
| Series hash | `xxh3_64` (xxhash-rust) | `xxh64` stand-in (`xxh3.zig`) | ⚠️ Different algorithm |
| Bit I/O | `BitWriter`/`BitReader` | Pure Zig (`codec.zig`) | ✅ Full |
| GorillaDoD timestamps | `encode_timestamps` | `encodeTimestamps` | ✅ Bit-exact |
| GorillaXor values | `encode_values` | `encodeValues` | ✅ Bit-exact |
| LEB128 varints | `put_varint`/`get_varint` | `putVarint`/`getVarint` | ✅ Full |
| Zigzag delta | `put_zigzag_delta` | `putZigzagDelta` | ✅ Full |
| VM decimal codec | `encode_univariate_candidates` | `encodeUnivariateCandidates` | ✅ Full |
| Footer | `Footer` (64 bytes) | `Footer` | ✅ Bit-exact |
| ChunkDirEntry | `ChunkDirEntry` (64 bytes) | `ChunkDirEntry` | ✅ Bit-exact |
| TailMeta | `TailMeta` (zstd) | `TailMeta` | ✅ Full |
| zstd | `zstd` crate | C interop (`zstd.zig`) | ✅ Full |
| BlockBuilder | Full (interning, mini-blocks, histograms) | Simplified | ⚠️ Partial |
| BlockReader | Full (S3, Arrow, coalescing, rayon) | Simplified (in-memory) | ⚠️ Partial |
| Roaring bitmaps | `roaring` crate | Sorted `ArrayList(u32)` | ⚠️ Simplified |
| Attribute indexes | `[inv][dict][fwd]` + mini-blocks | Not implemented | ❌ Missing |
| Histogram codecs | `0x12`/`0x13` chunks | Not implemented | ❌ Missing |
| Arrow output | `RecordBatch` streaming | Plain structs | ❌ Missing |
| S3/object_store | Async trait-based | Not implemented | ❌ Missing |
| Benchmark suite | `tmb-bench` | Not implemented | ❌ Missing |

## Code Size Comparison

| | Rust | Zig | Ratio |
|---|---|---|---|
| Core library | ~4,300 lines | ~2,200 lines | ~2x smaller |
| Tests | ~1,500 lines | ~500 lines (inline) | ~3x smaller |
| Total | ~8,100 lines | ~2,700 lines | ~3x smaller |

The Zig port is significantly smaller, but this is partly because it implements a subset of the functionality. The Rust codebase includes Arrow integration, S3 async I/O, Roaring bitmaps, histogram codecs, and an extensive test suite that the Zig port does not (yet) replicate.

## Key Language Differences

### 1. Memory Management

**Rust**: Ownership/borrow checker with RAII. Memory safety is enforced at compile time. The writer uses arena allocation patterns (`ValueArena`, `chunk_data`) to minimize allocations.

**Zig**: Manual memory management with allocators passed explicitly. No borrow checker — use-after-free and memory leaks are runtime concerns. The Zig port uses `defer` extensively for cleanup, which is verbose but explicit. `GeneralPurposeAllocator` catches leaks in tests.

```zig
// Zig: explicit allocator everywhere, defer for cleanup
const bytes = try allocator.alloc(u8, n);
defer allocator.free(bytes);

// Rust: ownership handles it automatically
let bytes: Vec<u8> = Vec::with_capacity(n); // freed automatically
```

### 2. Error Handling

**Rust**: `thiserror` derive macro creates rich error enums. `?` operator for propagation. Errors carry context (e.g., `TmbError::Corrupt(String)`).

**Zig**: Error sets are inferred. `try` for propagation. Errors are lightweight (no payloads by default) — you lose the "which section was corrupt" context unless you use error unions with payloads or logging.

```zig
// Zig: simple error set, no payload
return error.ChecksumMismatch;

// Rust: error with context
return Err(TmbError::ChecksumMismatch("footer"));
```

### 3. Build System & Dependencies

**Rust**: Cargo with crates.io ecosystem. Pulling in Arrow, Tokio, object_store, etc. is trivial but creates a heavy dependency tree (the Rust build takes minutes and pulls 100+ crates).

**Zig**: Built-in build system, no package manager (in 0.13). C interop is first-class — linking libzstd was straightforward. Standard library is smaller but covers basics. No async runtime in std (as of 0.13).

### 4. Bit Manipulation

Both languages excel here. Zig's `@bitCast`, `@truncate`, `@clz`, `@ctz` map directly to LLVM intrinsics. Rust's `to_bits()`, `from_bits()`, `leading_zeros()`, `trailing_zeros()` are equivalent. The Gorilla codecs are line-for-line comparable in both languages.

### 5. Compile Times

**Zig**: Near-instant incremental compilation. The entire Zig test suite builds and runs in ~1 second.

**Rust**: Cargo builds are slower, especially with large dependency trees (Arrow alone is massive). Incremental compilation helps but cold builds take minutes.

### 6. Ecosystem Maturity

**Rust**: Mature crates for everything — Arrow, Parquet, Roaring bitmaps, async runtimes, object stores. This is Rust's killer feature for data infrastructure.

**Zig**: Younger ecosystem. No Arrow equivalent, no Roaring bitmap library, no async object store abstraction. You'd need to write or bind everything yourself.

## What the Zig Port Does Well

1. **The codecs are a natural fit**: Bit-level compression (Gorilla, VM decimal) is straightforward in both languages. Zig's explicit integer types (`i64`, `u32`) and bit operations make the translation nearly mechanical.

2. **C interop for zstd**: Declaring extern functions and linking the system library was simpler than expected. No bindgen needed for a small API surface.

3. **Single binary, no runtime**: The Zig demo compiles to a standalone binary with no GC, no runtime, no async executor needed.

4. **Fast iteration**: Compile-test cycle is sub-second, making it pleasant to experiment with format changes.

## What's Missing (and Why It Matters)

The Zig port simplifies or omits several critical pieces:

1. **Roaring bitmaps**: The Rust version uses `croaring` for compressed postings lists. The Zig port uses a sorted `ArrayList(u32)` which is correct but uses significantly more memory for sparse bitmaps. A production port would need to bind `CRoaring` or implement the format.

2. **Attribute column indexes**: The `[inv][dict][fwd]` structure with mini-blocking for high-cardinality keys is the core innovation for attribute pruning. This is the most complex part of the format and was not ported.

3. **Histogram codecs**: Explicit (`0x12`) and exponential (`0x13`) histogram chunk encodings are substantial (~500 lines in Rust) and not yet ported.

4. **Arrow integration**: The Rust reader emits Arrow `RecordBatch`es for zero-copy integration with DataFusion. The Zig port returns plain structs.

5. **S3/async I/O**: The Rust reader's staged coalesced GETs against object stores is a major piece. The Zig port reads from an in-memory buffer.

6. **xxh3_64**: The Zig port uses xxh64 as a stand-in. Real xxh3_64 is significantly more complex to implement correctly.

## Performance Expectations

For the code that *was* ported (codecs, format structures), performance should be comparable — both compile to LLVM IR with similar optimization levels. The Gorilla and VM decimal codecs are branch-heavy bit manipulation where neither language has a significant advantage.

Where Rust pulls ahead in the full implementation:
- **Rayon parallelism** for chunk decoding
- **Arrow** for zero-copy columnar output
- **Tokio async** for concurrent S3 GETs
- **croaring** for efficient bitmap operations

Where Zig could pull ahead:
- **No async runtime overhead** for sync workloads
- **More predictable performance** (no borrow checker runtime checks, no iterator invalidation)
- **Smaller binary size** (no std lib bloat)

## Verdict

Zig is **viable for the codec/format layer** of a project like TimeBlock. The bit-level compression code translates cleanly, C interop handles zstd, and the compile-test loop is fast. 

However, for the **full system** (S3 I/O, Arrow integration, Roaring bitmaps, async scanning), Rust's ecosystem advantage is overwhelming. Porting those pieces to Zig would mean writing or binding libraries that already exist and are battle-tested in Rust.

The sweet spot for Zig here would be: **use Zig for the format codec library** (a `libtmb.zig` that reads/writes `.tmb` bytes) and expose it via C ABI to higher-level systems. The codecs are self-contained, performance-critical, and don't need the async/Arrow ecosystem.

## Building and Running

```bash
# Zig (requires libzstd)
cd zig
zig build test    # Run all tests
zig build run     # Run the demo

# Rust
cargo test --workspace           # Run all tests
cargo run --release -p tmb-bench -- size --series 10000 --samples 240
```
