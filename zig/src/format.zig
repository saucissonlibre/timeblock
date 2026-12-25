const std = @import("std");
const codec = @import("codec.zig");
const crc32c = @import("crc32c.zig");

pub const MAGIC = [4]u8{ 'T', 'M', 'B', 0 };
pub const VERSION: u16 = 4;
pub const FLAG_ONE_CHUNK_PER_SERIES: u16 = 0x0001;
pub const CHUNK_FLAG_ZSTD: u8 = 0x02;
pub const DICT_MINI_BLOCK_MIN: u32 = 256;
pub const MAX_MINI_BLOCKS_PER_KEY: u32 = 128;
pub const KEY_FLAG_MONOLITHIC: u8 = 0;
pub const KEY_FLAG_BLOCKED: u8 = 1;
pub const CODEC_GORILLA: u8 = 0x11;
pub const CODEC_HISTOGRAM: u8 = 0x12;
pub const CODEC_EXP_HISTOGRAM: u8 = 0x13;
pub const CODEC_VM_DECIMAL: u8 = 0x21;
pub const FOOTER_LEN: usize = 64;
pub const CHUNK_DIR_ENTRY_LEN: usize = 64;
pub const MAX_SAMPLES_PER_CHUNK: usize = 1024;
pub const MAX_CHUNK_SAMPLES_CAP: usize = 8192;
pub const MAX_HISTOGRAM_SAMPLES_PER_CHUNK: usize = 256;
pub const ZSTD_LEVEL: i32 = 3;
pub const CHUNK_DIR_PAGE_SIZE: usize = 4096;

pub fn miniBlockSize(cardinality: u32) u32 {
    return @max((cardinality + MAX_MINI_BLOCKS_PER_KEY - 1) / MAX_MINI_BLOCKS_PER_KEY, DICT_MINI_BLOCK_MIN);
}

pub fn isKnownCodec(c: u8) bool {
    return c == CODEC_GORILLA or c == CODEC_HISTOGRAM or c == CODEC_EXP_HISTOGRAM or c == CODEC_VM_DECIMAL;
}

/// Little-endian bounds-checked reader over a byte slice.
pub const Cur = struct {
    buf: []const u8,
    pos: usize,

    pub fn init(buf: []const u8) Cur {
        return .{ .buf = buf, .pos = 0 };
    }

    pub fn take(self: *Cur, n: usize) ![]const u8 {
        const end = self.pos + n;
        if (end > self.buf.len) return error.UnexpectedEndOfSection;
        const s = self.buf[self.pos..end];
        self.pos = end;
        return s;
    }

    pub fn readU8(self: *Cur) !u8 {
        return (try self.take(1))[0];
    }

    pub fn readU16(self: *Cur) !u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }

    pub fn readU32(self: *Cur) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    pub fn readU64(self: *Cur) !u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    pub fn readI64(self: *Cur) !i64 {
        return std.mem.readInt(i64, (try self.take(8))[0..8], .little);
    }

    pub fn readF64(self: *Cur) !f64 {
        return @bitCast(try self.readU64());
    }

    pub fn string(self: *Cur, allocator: std.mem.Allocator) ![]u8 {
        const n = try self.readU32();
        const bytes = try self.take(n);
        return allocator.dupe(u8, bytes);
    }
};

pub fn putStr(buf: *std.array_list.Managed(u8), s: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(s.len), .little);
    try buf.appendSlice(&len_buf);
    try buf.appendSlice(s);
}

pub const Footer = struct {
    flags: u16,
    num_series: u32,
    num_chunks: u32,
    min_ts: i64,
    max_ts: i64,
    series_hashes_offset: u64,
    chunk_dir_offset: u64,
    tail_meta_offset: u64,
    tail_meta_len: u32,

    pub fn oneChunkPerSeries(self: Footer) bool {
        return self.flags & FLAG_ONE_CHUNK_PER_SERIES != 0;
    }

    pub fn fileLen(self: Footer) u64 {
        return self.tail_meta_offset + self.tail_meta_len + FOOTER_LEN;
    }

    pub fn encode(self: Footer) [FOOTER_LEN]u8 {
        var b: [FOOTER_LEN]u8 = undefined;
        var pos: usize = 0;
        @memcpy(b[pos..][0..4], &MAGIC);
        pos += 4;
        std.mem.writeInt(u16, b[pos..][0..2], VERSION, .little);
        pos += 2;
        std.mem.writeInt(u16, b[pos..][0..2], self.flags, .little);
        pos += 2;
        std.mem.writeInt(u32, b[pos..][0..4], self.num_series, .little);
        pos += 4;
        std.mem.writeInt(u32, b[pos..][0..4], self.num_chunks, .little);
        pos += 4;
        std.mem.writeInt(i64, b[pos..][0..8], self.min_ts, .little);
        pos += 8;
        std.mem.writeInt(i64, b[pos..][0..8], self.max_ts, .little);
        pos += 8;
        std.mem.writeInt(u64, b[pos..][0..8], self.series_hashes_offset, .little);
        pos += 8;
        std.mem.writeInt(u64, b[pos..][0..8], self.chunk_dir_offset, .little);
        pos += 8;
        std.mem.writeInt(u64, b[pos..][0..8], self.tail_meta_offset, .little);
        pos += 8;
        std.mem.writeInt(u32, b[pos..][0..4], self.tail_meta_len, .little);
        pos += 4;
        const crc = crc32c.crc32c(b[0..pos]);
        std.mem.writeInt(u32, b[pos..][0..4], crc, .little);
        return b;
    }

    pub fn decode(b: []const u8) !Footer {
        if (b.len != FOOTER_LEN) return error.BadFooterLength;
        if (!std.mem.eql(u8, b[0..4], &MAGIC)) return error.BadMagic;
        const expected_crc = std.mem.readInt(u32, b[60..64], .little);
        if (crc32c.crc32c(b[0..60]) != expected_crc) return error.ChecksumMismatch;

        var c = Cur.init(b);
        _ = try c.take(4); // magic
        const version = try c.readU16();
        if (version != VERSION) return error.UnsupportedVersion;

        const f = Footer{
            .flags = try c.readU16(),
            .num_series = try c.readU32(),
            .num_chunks = try c.readU32(),
            .min_ts = try c.readI64(),
            .max_ts = try c.readI64(),
            .series_hashes_offset = try c.readU64(),
            .chunk_dir_offset = try c.readU64(),
            .tail_meta_offset = try c.readU64(),
            .tail_meta_len = try c.readU32(),
        };
        if (f.series_hashes_offset > f.chunk_dir_offset or f.chunk_dir_offset > f.tail_meta_offset) {
            return error.FooterOffsetsOutOfOrder;
        }
        return f;
    }
};

pub const ChunkDirEntry = struct {
    data_offset: u64,
    data_len: u32,
    sample_count: u16,
    codec: u8,
    flags: u8,
    min_ts: i64,
    max_ts: i64,
    min_val: f64,
    max_val: f64,
    sum_val: f64,
    data_crc32c: u32,
    series_id: u32,

    pub fn encodeInto(self: ChunkDirEntry, b: *std.array_list.Managed(u8)) !void {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, self.data_offset, .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(u32, tmp[0..4], self.data_len, .little);
        try b.appendSlice(tmp[0..4]);
        std.mem.writeInt(u16, tmp[0..2], self.sample_count, .little);
        try b.appendSlice(tmp[0..2]);
        try b.append(self.codec);
        try b.append(self.flags);
        std.mem.writeInt(i64, &tmp, self.min_ts, .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(i64, &tmp, self.max_ts, .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(u64, &tmp, @bitCast(self.min_val), .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(u64, &tmp, @bitCast(self.max_val), .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(u64, &tmp, @bitCast(self.sum_val), .little);
        try b.appendSlice(&tmp);
        std.mem.writeInt(u32, tmp[0..4], self.data_crc32c, .little);
        try b.appendSlice(tmp[0..4]);
        std.mem.writeInt(u32, tmp[0..4], self.series_id, .little);
        try b.appendSlice(tmp[0..4]);
    }

    pub fn decode(b: []const u8) !ChunkDirEntry {
        if (b.len != CHUNK_DIR_ENTRY_LEN) return error.BadChunkDirEntryLength;
        var c = Cur.init(b);
        const e = ChunkDirEntry{
            .data_offset = try c.readU64(),
            .data_len = try c.readU32(),
            .sample_count = try c.readU16(),
            .codec = try c.readU8(),
            .flags = try c.readU8(),
            .min_ts = try c.readI64(),
            .max_ts = try c.readI64(),
            .min_val = try c.readF64(),
            .max_val = try c.readF64(),
            .sum_val = try c.readF64(),
            .data_crc32c = try c.readU32(),
            .series_id = try c.readU32(),
        };
        if (!isKnownCodec(e.codec) or e.sample_count == 0 or e.sample_count > MAX_CHUNK_SAMPLES_CAP) {
            return error.BadChunkDirEntry;
        }
        return e;
    }
};

pub const ChunkDirPageMeta = struct {
    meta_len: u32,
    rollups_len: u32,
};

/// Columnar chunk directory encoding result: metadata and rollups are
/// compressed separately so zstd optimizes each independently.
pub const ChunkDirColumnarResult = struct {
    meta: []u8,
    rollups: []u8,
};

/// Columnar chunk directory encoding.
/// Groups similar fields together so zstd compresses far more effectively
/// than the row-based 64-byte struct (640KB → ~80KB raw for 10K entries).
///
/// Meta layout (all little-endian):
///   count: u16
///   first_data_offset: u64, first_series_id: u32
///   series_id deltas: varint × (count-1)
///   data_lens: varint × count
///   sample_counts: varint × count
///   codecs: u8 × count
///   flags: u8 × count
///   min_ts: u32 len + Gorilla-encoded timestamps
///   max_ts: u32 len + Gorilla-encoded timestamps
///   data_crc32cs: u32 × count
///   crc32: u32 (of all preceding meta bytes)
///
/// Rollups layout:
///   min_vals: f64 × count
///   max_vals: f64 × count
///   sum_vals: f64 × count
///   crc32: u32
pub fn encodeChunkDirColumnar(allocator: std.mem.Allocator, entries: []const ChunkDirEntry) !ChunkDirColumnarResult {
    const codec_mod = @import("codec.zig");
    var b = std.array_list.Managed(u8).init(allocator);
    errdefer b.deinit();

    const count = entries.len;
    if (count == 0) return .{ .meta = try b.toOwnedSlice(), .rollups = try allocator.alloc(u8, 0) };
    if (count > 65535) return error.TooManyChunks;

    var tmp: [8]u8 = undefined;

    // Header
    std.mem.writeInt(u16, tmp[0..2], @intCast(count), .little);
    try b.appendSlice(tmp[0..2]);
    std.mem.writeInt(u64, &tmp, entries[0].data_offset, .little);
    try b.appendSlice(&tmp);
    std.mem.writeInt(u32, tmp[0..4], entries[0].series_id, .little);
    try b.appendSlice(tmp[0..4]);

    // Series ID deltas (varint)
    for (entries[1..], 0..) |e, i| {
        const delta = e.series_id - entries[i].series_id;
        try codec_mod.putVarint(&b, delta);
    }

    // Data lengths (varint)
    for (entries) |e| try codec_mod.putVarint(&b, e.data_len);

    // Sample counts (varint)
    for (entries) |e| try codec_mod.putVarint(&b, @as(u32, e.sample_count));

    // Codecs (u8)
    for (entries) |e| try b.append(e.codec);

    // Flags (u8)
    for (entries) |e| try b.append(e.flags);

    // min_ts column (Gorilla-encoded)
    {
        const ts = try allocator.alloc(i64, count);
        defer allocator.free(ts);
        for (entries, 0..) |e, i| ts[i] = e.min_ts;
        const encoded = try codec_mod.encodeTimestamps(allocator, ts);
        defer allocator.free(encoded);
        std.mem.writeInt(u32, tmp[0..4], @intCast(encoded.len), .little);
        try b.appendSlice(tmp[0..4]);
        try b.appendSlice(encoded);
    }

    // max_ts column (Gorilla-encoded)
    {
        const ts = try allocator.alloc(i64, count);
        defer allocator.free(ts);
        for (entries, 0..) |e, i| ts[i] = e.max_ts;
        const encoded = try codec_mod.encodeTimestamps(allocator, ts);
        defer allocator.free(encoded);
        std.mem.writeInt(u32, tmp[0..4], @intCast(encoded.len), .little);
        try b.appendSlice(tmp[0..4]);
        try b.appendSlice(encoded);
    }

    // data_crc32c column (u32)
    for (entries) |e| {
        std.mem.writeInt(u32, tmp[0..4], e.data_crc32c, .little);
        try b.appendSlice(tmp[0..4]);
    }

    // CRC32 of all preceding meta bytes
    const crc = crc32c.crc32c(b.items);
    std.mem.writeInt(u32, tmp[0..4], crc, .little);
    try b.appendSlice(tmp[0..4]);

    const meta = try b.toOwnedSlice();

    // Rollups blob: min_val, max_val, sum_val columns (Gorilla XOR encoded)
    var r = std.array_list.Managed(u8).init(allocator);
    errdefer r.deinit();

    // min_val column (Gorilla XOR)
    {
        const vals = try allocator.alloc(f64, count);
        defer allocator.free(vals);
        for (entries, 0..) |e, i| vals[i] = e.min_val;
        const encoded = try codec_mod.encodeValues(allocator, vals);
        defer allocator.free(encoded);
        std.mem.writeInt(u32, tmp[0..4], @intCast(encoded.len), .little);
        try r.appendSlice(tmp[0..4]);
        try r.appendSlice(encoded);
    }

    // max_val column (Gorilla XOR)
    {
        const vals = try allocator.alloc(f64, count);
        defer allocator.free(vals);
        for (entries, 0..) |e, i| vals[i] = e.max_val;
        const encoded = try codec_mod.encodeValues(allocator, vals);
        defer allocator.free(encoded);
        std.mem.writeInt(u32, tmp[0..4], @intCast(encoded.len), .little);
        try r.appendSlice(tmp[0..4]);
        try r.appendSlice(encoded);
    }

    // sum_val column (Gorilla XOR)
    {
        const vals = try allocator.alloc(f64, count);
        defer allocator.free(vals);
        for (entries, 0..) |e, i| vals[i] = e.sum_val;
        const encoded = try codec_mod.encodeValues(allocator, vals);
        defer allocator.free(encoded);
        std.mem.writeInt(u32, tmp[0..4], @intCast(encoded.len), .little);
        try r.appendSlice(tmp[0..4]);
        try r.appendSlice(encoded);
    }

    const rcrc = crc32c.crc32c(r.items);
    std.mem.writeInt(u32, tmp[0..4], rcrc, .little);
    try r.appendSlice(tmp[0..4]);

    return .{ .meta = meta, .rollups = try r.toOwnedSlice() };
}

/// Decodes columnar chunk directory data back into entries.
/// Takes both the meta blob and the rollups blob (already decompressed).
pub fn decodeChunkDirColumnar(allocator: std.mem.Allocator, meta: []const u8, rollups: []const u8, num_chunks: usize) ![]ChunkDirEntry {
    const codec_mod = @import("codec.zig");
    if (num_chunks == 0) return allocator.alloc(ChunkDirEntry, 0);
    if (meta.len < 18) return error.InvalidChunkDir;

    // Verify CRC32 (last 4 bytes of meta)
    const expected_crc = std.mem.readInt(u32, meta[meta.len - 4 ..][0..4], .little);
    const actual_crc = crc32c.crc32c(meta[0 .. meta.len - 4]);
    if (expected_crc != actual_crc) return error.ChunkDirCrcMismatch;

    var pos: usize = 0;
    const count = std.mem.readInt(u16, meta[0..2], .little);
    if (count != num_chunks) return error.ChunkDirCountMismatch;
    pos = 2;

    const entries = try allocator.alloc(ChunkDirEntry, count);
    errdefer allocator.free(entries);

    // Header
    const first_data_offset = std.mem.readInt(u64, meta[pos..][0..8], .little);
    pos += 8;
    const first_series_id = std.mem.readInt(u32, meta[pos..][0..4], .little);
    pos += 4;

    entries[0].data_offset = first_data_offset;
    entries[0].series_id = first_series_id;

    // Series ID deltas
    for (1..count) |i| {
        const delta = try codec_mod.getVarint(meta, &pos);
        entries[i].series_id = entries[i - 1].series_id + @as(u32, @intCast(delta));
    }

    // Data lengths
    for (0..count) |i| {
        entries[i].data_len = @intCast(try codec_mod.getVarint(meta, &pos));
    }

    // Sample counts
    for (0..count) |i| {
        entries[i].sample_count = @intCast(try codec_mod.getVarint(meta, &pos));
    }

    // Codecs
    for (0..count) |i| {
        entries[i].codec = meta[pos];
        pos += 1;
    }

    // Flags
    for (0..count) |i| {
        entries[i].flags = meta[pos];
        pos += 1;
    }

    // min_ts column
    {
        const ts_len = std.mem.readInt(u32, meta[pos..][0..4], .little);
        pos += 4;
        const ts = try codec_mod.decodeTimestamps(allocator, meta[pos .. pos + ts_len], count);
        defer allocator.free(ts);
        pos += ts_len;
        for (0..count) |i| entries[i].min_ts = ts[i];
    }

    // max_ts column
    {
        const ts_len = std.mem.readInt(u32, meta[pos..][0..4], .little);
        pos += 4;
        const ts = try codec_mod.decodeTimestamps(allocator, meta[pos .. pos + ts_len], count);
        defer allocator.free(ts);
        pos += ts_len;
        for (0..count) |i| entries[i].max_ts = ts[i];
    }

    // data_crc32c column
    for (0..count) |i| {
        entries[i].data_crc32c = std.mem.readInt(u32, meta[pos..][0..4], .little);
        pos += 4;
    }

    // Decode rollups blob (Gorilla XOR encoded columns)
    if (rollups.len >= 4) {
        const expected_rcrc = std.mem.readInt(u32, rollups[rollups.len - 4 ..][0..4], .little);
        const actual_rcrc = crc32c.crc32c(rollups[0 .. rollups.len - 4]);
        if (expected_rcrc != actual_rcrc) return error.ChunkDirRollupsCrcMismatch;

        var rpos: usize = 0;
        // min_val column
        {
            const val_len = std.mem.readInt(u32, rollups[rpos..][0..4], .little);
            rpos += 4;
            const vals = try codec_mod.decodeValues(allocator, rollups[rpos .. rpos + val_len], count);
            defer allocator.free(vals);
            rpos += val_len;
            for (0..count) |i| entries[i].min_val = vals[i];
        }
        // max_val column
        {
            const val_len = std.mem.readInt(u32, rollups[rpos..][0..4], .little);
            rpos += 4;
            const vals = try codec_mod.decodeValues(allocator, rollups[rpos .. rpos + val_len], count);
            defer allocator.free(vals);
            rpos += val_len;
            for (0..count) |i| entries[i].max_val = vals[i];
        }
        // sum_val column
        {
            const val_len = std.mem.readInt(u32, rollups[rpos..][0..4], .little);
            rpos += 4;
            const vals = try codec_mod.decodeValues(allocator, rollups[rpos .. rpos + val_len], count);
            defer allocator.free(vals);
            rpos += val_len;
            for (0..count) |i| entries[i].sum_val = vals[i];
        }
    } else {
        // No rollups — set to NaN
        for (0..count) |i| {
            entries[i].min_val = std.math.nan(f64);
            entries[i].max_val = std.math.nan(f64);
            entries[i].sum_val = std.math.nan(f64);
        }
    }

    // Compute data_offset for entries 1..count (contiguous)
    for (1..count) |i| {
        entries[i].data_offset = entries[i - 1].data_offset + entries[i - 1].data_len;
    }

    return entries;
}

pub const MetricMeta = struct {
    name: []const u8,
    unit: []const u8,
    kind: u8,
    temporality: u8,
    is_monotonic: bool,
    first_sid: u32,
    series_count: u32,
    min_ts: i64,
    max_ts: i64,
};

pub const MiniBlockMeta = struct {
    first_val: []const u8,
    last_val: []const u8,
    first_vid: u32,
    val_count: u32,
    offset: u64,
    len: u32,
};

pub const KeyMeta = struct {
    scope: u8,
    name: []const u8,
    cardinality: u32,
    key_flags: u8,
    inv_offset: u64,
    inv_len: u32,
    dict_offset: u64,
    dict_len: u32,
    fwd_offset: u64,
    fwd_len: u32,
    mini_blocks: []MiniBlockMeta,

    pub fn isBlocked(self: KeyMeta) bool {
        return self.key_flags == KEY_FLAG_BLOCKED;
    }

    pub fn blockSize(self: KeyMeta) u32 {
        return miniBlockSize(self.cardinality);
    }
};

pub const TailMeta = struct {
    series_chunk_idx_offset: u64,
    metrics: []MetricMeta,
    keys: []KeyMeta,
    dir_pages: []ChunkDirPageMeta,

    pub fn encode(self: TailMeta, allocator: std.mem.Allocator) ![]u8 {
        var b = std.array_list.Managed(u8).init(allocator);
        defer b.deinit();

        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, self.series_chunk_idx_offset, .little);
        try b.appendSlice(&tmp);

        std.mem.writeInt(u32, tmp[0..4], @intCast(self.metrics.len), .little);
        try b.appendSlice(tmp[0..4]);
        for (self.metrics) |m| {
            try putStr(&b, m.name);
            try putStr(&b, m.unit);
            try b.append(m.kind);
            try b.append(m.temporality);
            try b.append(@intFromBool(m.is_monotonic));
            std.mem.writeInt(u32, tmp[0..4], m.first_sid, .little);
            try b.appendSlice(tmp[0..4]);
            std.mem.writeInt(u32, tmp[0..4], m.series_count, .little);
            try b.appendSlice(tmp[0..4]);
            std.mem.writeInt(i64, &tmp, m.min_ts, .little);
            try b.appendSlice(&tmp);
            std.mem.writeInt(i64, &tmp, m.max_ts, .little);
            try b.appendSlice(&tmp);
        }

        std.mem.writeInt(u32, tmp[0..4], @intCast(self.keys.len), .little);
        try b.appendSlice(tmp[0..4]);
        for (self.keys) |k| {
            try b.append(k.scope);
            try putStr(&b, k.name);
            try b.append(k.key_flags);
            std.mem.writeInt(u32, tmp[0..4], k.cardinality, .little);
            try b.appendSlice(tmp[0..4]);
            inline for (.{ .{ k.inv_offset, k.inv_len }, .{ k.dict_offset, k.dict_len }, .{ k.fwd_offset, k.fwd_len } }) |pair| {
                std.mem.writeInt(u64, &tmp, pair[0], .little);
                try b.appendSlice(&tmp);
                std.mem.writeInt(u32, tmp[0..4], pair[1], .little);
                try b.appendSlice(tmp[0..4]);
            }
            std.mem.writeInt(u32, tmp[0..4], @intCast(k.mini_blocks.len), .little);
            try b.appendSlice(tmp[0..4]);
            for (k.mini_blocks) |mb| {
                try putStr(&b, mb.first_val);
                try putStr(&b, mb.last_val);
                std.mem.writeInt(u32, tmp[0..4], mb.first_vid, .little);
                try b.appendSlice(tmp[0..4]);
                std.mem.writeInt(u32, tmp[0..4], mb.val_count, .little);
                try b.appendSlice(tmp[0..4]);
                std.mem.writeInt(u64, &tmp, mb.offset, .little);
                try b.appendSlice(&tmp);
                std.mem.writeInt(u32, tmp[0..4], mb.len, .little);
                try b.appendSlice(tmp[0..4]);
            }
        }

        std.mem.writeInt(u32, tmp[0..4], @intCast(self.dir_pages.len), .little);
        try b.appendSlice(tmp[0..4]);
        for (self.dir_pages) |p| {
            std.mem.writeInt(u32, tmp[0..4], p.meta_len, .little);
            try b.appendSlice(tmp[0..4]);
            std.mem.writeInt(u32, tmp[0..4], p.rollups_len, .little);
            try b.appendSlice(tmp[0..4]);
        }

        const crc = crc32c.crc32c(b.items);
        std.mem.writeInt(u32, tmp[0..4], crc, .little);
        try b.appendSlice(tmp[0..4]);

        // Compress with zstd (via C interop)
        return @import("zstd.zig").compress(allocator, b.items, ZSTD_LEVEL);
    }

    pub fn decode(allocator: std.mem.Allocator, stored: []const u8) !TailMeta {
        const b = try @import("zstd.zig").decompress(allocator, stored);
        defer allocator.free(b);
        if (b.len < 4) return error.TailMetaTooShort;

        const payload = b[0 .. b.len - 4];
        const expected_crc = std.mem.readInt(u32, b[b.len - 4 ..][0..4], .little);
        if (crc32c.crc32c(payload) != expected_crc) return error.ChecksumMismatch;

        var c = Cur.init(payload);
        const series_chunk_idx_offset = try c.readU64();

        const n_metrics = try c.readU32();
        var metrics = try allocator.alloc(MetricMeta, @min(n_metrics, 1 << 16));
        var metrics_len: usize = 0;
        for (0..n_metrics) |_| {
            if (metrics_len >= metrics.len) break;
            metrics[metrics_len] = .{
                .name = try c.string(allocator),
                .unit = try c.string(allocator),
                .kind = try c.readU8(),
                .temporality = try c.readU8(),
                .is_monotonic = (try c.readU8()) != 0,
                .first_sid = try c.readU32(),
                .series_count = try c.readU32(),
                .min_ts = try c.readI64(),
                .max_ts = try c.readI64(),
            };
            metrics_len += 1;
        }

        const n_keys = try c.readU32();
        var keys = try allocator.alloc(KeyMeta, @min(n_keys, 1 << 16));
        var keys_len: usize = 0;
        for (0..n_keys) |_| {
            if (keys_len >= keys.len) break;
            const scope = try c.readU8();
            const name = try c.string(allocator);
            const key_flags = try c.readU8();
            if (key_flags != KEY_FLAG_MONOLITHIC and key_flags != KEY_FLAG_BLOCKED) {
                return error.BadKeyFlags;
            }
            const cardinality = try c.readU32();
            const inv_offset = try c.readU64();
            const inv_len = try c.readU32();
            const dict_offset = try c.readU64();
            const dict_len = try c.readU32();
            const fwd_offset = try c.readU64();
            const fwd_len = try c.readU32();
            const n_mb = try c.readU32();
            var mini_blocks = try allocator.alloc(MiniBlockMeta, n_mb);
            for (0..n_mb) |i| {
                mini_blocks[i] = .{
                    .first_val = try c.string(allocator),
                    .last_val = try c.string(allocator),
                    .first_vid = try c.readU32(),
                    .val_count = try c.readU32(),
                    .offset = try c.readU64(),
                    .len = try c.readU32(),
                };
            }
            keys[keys_len] = .{
                .scope = scope,
                .name = name,
                .cardinality = cardinality,
                .key_flags = key_flags,
                .inv_offset = inv_offset,
                .inv_len = inv_len,
                .dict_offset = dict_offset,
                .dict_len = dict_len,
                .fwd_offset = fwd_offset,
                .fwd_len = fwd_len,
                .mini_blocks = mini_blocks,
            };
            keys_len += 1;
        }

        const n_pages = try c.readU32();
        var dir_pages = try allocator.alloc(ChunkDirPageMeta, @min(n_pages, 1 << 20));
        var pages_len: usize = 0;
        for (0..n_pages) |_| {
            if (pages_len >= dir_pages.len) break;
            dir_pages[pages_len] = .{
                .meta_len = try c.readU32(),
                .rollups_len = try c.readU32(),
            };
            pages_len += 1;
        }

        if (c.pos != payload.len) return error.TrailingBytesInTailMeta;

        return .{
            .series_chunk_idx_offset = series_chunk_idx_offset,
            .metrics = metrics[0..metrics_len],
            .keys = keys[0..keys_len],
            .dir_pages = dir_pages[0..pages_len],
        };
    }
};

// ---- Tests ----

test "footer round trip" {
    const f = Footer{
        .flags = FLAG_ONE_CHUNK_PER_SERIES,
        .num_series = 3,
        .num_chunks = 3,
        .min_ts = -5,
        .max_ts = 99,
        .series_hashes_offset = 100,
        .chunk_dir_offset = 124,
        .tail_meta_offset = 316,
        .tail_meta_len = 40,
    };
    const b = f.encode();
    try std.testing.expectEqualSlices(u8, "TMB\x00", b[0..4]);
    const decoded = try Footer.decode(&b);
    try std.testing.expectEqual(f.flags, decoded.flags);
    try std.testing.expectEqual(f.num_series, decoded.num_series);
    try std.testing.expectEqual(f.tail_meta_offset, decoded.tail_meta_offset);
}

test "footer detects corruption" {
    const f = Footer{
        .flags = 0,
        .num_series = 1,
        .num_chunks = 1,
        .min_ts = 0,
        .max_ts = 1,
        .series_hashes_offset = 0,
        .chunk_dir_offset = 8,
        .tail_meta_offset = 16,
        .tail_meta_len = 4,
    };
    var b = f.encode();
    b[20] ^= 1;
    try std.testing.expectError(error.ChecksumMismatch, Footer.decode(&b));
}

test "chunk dir entry is 64 bytes" {
    const e = ChunkDirEntry{
        .data_offset = 7,
        .data_len = 9,
        .sample_count = 1024,
        .codec = CODEC_GORILLA,
        .flags = CHUNK_FLAG_ZSTD,
        .min_ts = 1,
        .max_ts = 2,
        .min_val = std.math.nan(f64),
        .max_val = -0.0,
        .sum_val = 3.5,
        .data_crc32c = 0xDEADBEEF,
        .series_id = 42,
    };
    var b = std.array_list.Managed(u8).init(std.testing.allocator);
    defer b.deinit();
    try e.encodeInto(&b);
    try std.testing.expectEqual(@as(usize, CHUNK_DIR_ENTRY_LEN), b.items.len);
    try std.testing.expectEqual(@as(u8, 0x11), b.items[14]);
    const d = try ChunkDirEntry.decode(b.items);
    try std.testing.expectEqual(@as(u32, 42), d.series_id);
}
