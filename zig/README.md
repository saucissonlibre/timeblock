# TimeBlock — Zig Port

A Zig implementation of the `.tmb` v4 format core (codecs + basic writer/reader).

See [COMPARISON.md](COMPARISON.md) for a detailed comparison with the Rust original.

## Status

This is a **proof-of-concept port** covering the univariate metric path:

- ✅ CRC32C, xxh64 (stand-in for xxh3_64)
- ✅ GorillaDoD timestamp codec (bit-exact)
- ✅ GorillaXor value codec (bit-exact)
- ✅ VM decimal codec (`0x21`)
- ✅ LEB128 varints, zigzag delta encoding
- ✅ Footer, ChunkDirEntry, TailMeta structures
- ✅ zstd via C interop
- ✅ Basic BlockBuilder / BlockReader with scan filters
- ❌ Roaring bitmap attribute indexes (`[inv][dict][fwd]`)
- ❌ Histogram codecs (`0x12`/`0x13`)
- ❌ Arrow output, S3/async I/O, mini-blocked keys

## Building

Requires Zig 0.13+ and libzstd:

```bash
# Debian/Ubuntu
apt install libzstd-dev

# Build and test
zig build test

# Run demo
zig build run
```

If libzstd.so is not in the standard path, create a symlink:
```bash
mkdir -p /tmp/zstd-lib
ln -sf /usr/lib/x86_64-linux-gnu/libzstd.so.1 /tmp/zstd-lib/libzstd.so
```

## Layout

| File | Contents |
|---|---|
| `src/crc32c.zig` | CRC32C (Castagnoli) checksum |
| `src/xxh3.zig` | xxh64 hash (stand-in for xxh3_64) |
| `src/codec.zig` | BitWriter/Reader, GorillaDoD, GorillaXor, varints, zigzag |
| `src/vm_decimal.zig` | VM decimal chunk codec (`0x21`) |
| `src/format.zig` | Footer, ChunkDirEntry, TailMeta, Cur reader |
| `src/model.zig` | AttrKey, SeriesDescriptor, Sample, histogram types |
| `src/zstd.zig` | zstd C interop |
| `src/tmb.zig` | BlockBuilder, BlockReader, Bitmap, tests |
| `src/main.zig` | Demo application |
