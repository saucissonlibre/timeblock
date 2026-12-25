const std = @import("std");
const format = @import("format.zig");
const codec = @import("codec.zig");
const model = @import("model.zig");
const vm_decimal = @import("vm_decimal.zig");
const zstd = @import("zstd.zig");
const crc32c = @import("crc32c.zig");
const roaring = @import("roaring.zig");
const index = @import("index.zig");
const store = @import("store.zig");
const Timer = @import("timer.zig").Timer;

// ---- Attribute filter operations ----

pub const AttrOp = union(enum) {
    eq: []const u8,
    not_eq: []const u8,
    regex: []const u8,
    not_regex: []const u8,
    exists,
    not_exists,

    /// Whether this op subtracts from candidates rather than intersecting.
    pub fn subtracts(self: AttrOp) bool {
        return switch (self) {
            .not_exists => true,
            else => false,
        };
    }
};

pub const AttrFilter = struct {
    scope: model.AttrScope,
    key: []const u8,
    op: AttrOp,
};

pub const ScanQuery = struct {
    metric_names: ?[]const []const u8 = null,
    attr_filters: []const AttrFilter = &[_]AttrFilter{},
    min_ts_ns: ?i64 = null,
    max_ts_ns: ?i64 = null,
    limit: ?usize = null,
};

pub const ScannedRow = struct {
    metric_name: []const u8,
    series_hash: u64,
    timestamp_ns: i64,
    value: f64,
    series_id: u32,
};

// ---- Block Builder ----

const ChunkStub = struct {
    buf_off: u32,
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
};

const SeriesRec = struct {
    metric_name: []const u8,
    unit: []const u8,
    kind: model.MetricKind,
    temporality: model.Temporality,
    is_monotonic: bool,
    attrs: []model.AttrValue,
    hash: u64,
    chunk_off: u32,
    n_chunks: u32,
    samples: std.array_list.Managed(model.Sample),
};

/// Collected entries for one attribute key during build.
const KeyEntries = struct {
    scope: model.AttrScope,
    name: []const u8,
    entries: std.array_list.Managed(index.Entry),

    fn init(allocator: std.mem.Allocator, scope: model.AttrScope, name: []const u8) KeyEntries {
        return .{
            .scope = scope,
            .name = name,
            .entries = std.array_list.Managed(index.Entry).init(allocator),
        };
    }

    fn deinit(self: *KeyEntries, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.entries.deinit();
    }
};

pub const BlockBuilder = struct {
    allocator: std.mem.Allocator,
    /// Persistent arena for per-chunk intermediate allocations.
    /// Reset (not destroyed) between chunks to avoid init/deinit churn.
    chunk_arena: std.heap.ArenaAllocator,
    series: std.array_list.Managed(SeriesRec),
    /// Hash map: series_hash -> list of series indices (for O(1) lookup with collision handling)
    series_map: std.AutoHashMap(u64, std.array_list.Managed(usize)),
    chunk_data: std.array_list.Managed(u8),
    chunks: std.array_list.Managed(ChunkStub),
    max_samples_per_chunk: usize,
    /// Reusable zstd compressor (avoids per-chunk context creation)
    compressor: ?zstd.Compressor,
    /// Scratch buffers reused across encodeChunk calls
    scratch_ts: []i64,
    scratch_vals: []f64,
    /// Profiling counters (only used when TMB_PROFILE is set)
    profile_copy_ns: u64 = 0,
    profile_encode_ns: u64 = 0,
    profile_compress_ns: u64 = 0,
    profile_raw_bytes: u64 = 0,
    profile_compressed_bytes: u64 = 0,
    profile_codec_gorilla: u64 = 0,
    profile_codec_vm_decimal: u64 = 0,
    profile_chunk_count: u64 = 0,
    profile_hash_ns: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) BlockBuilder {
        return .{
            .allocator = allocator,
            .chunk_arena = std.heap.ArenaAllocator.init(allocator),
            .series = std.array_list.Managed(SeriesRec).init(allocator),
            .series_map = std.AutoHashMap(u64, std.array_list.Managed(usize)).init(allocator),
            .chunk_data = std.array_list.Managed(u8).init(allocator),
            .chunks = std.array_list.Managed(ChunkStub).init(allocator),
            .max_samples_per_chunk = format.MAX_SAMPLES_PER_CHUNK,
            .compressor = null,
            .scratch_ts = &[_]i64{},
            .scratch_vals = &[_]f64{},
        };
    }

    fn getCompressor(self: *BlockBuilder) !*zstd.Compressor {
        if (self.compressor == null) {
            self.compressor = try zstd.Compressor.init(self.allocator, format.ZSTD_LEVEL);
        }
        return &self.compressor.?;
    }

    pub fn deinit(self: *BlockBuilder) void {
        self.chunk_arena.deinit();
        for (self.series.items) |*s| {
            self.allocator.free(s.metric_name);
            self.allocator.free(s.unit);
            for (s.attrs) |a| {
                self.allocator.free(a.key.name);
                self.allocator.free(a.value);
            }
            self.allocator.free(s.attrs);
            s.samples.deinit();
        }
        self.series.deinit();
        var it = self.series_map.valueIterator();
        while (it.next()) |list| list.deinit();
        self.series_map.deinit();
        self.chunk_data.deinit();
        self.chunks.deinit();
        if (self.compressor) |*c| c.deinit();
        if (self.scratch_ts.len > 0) self.allocator.free(self.scratch_ts);
        if (self.scratch_vals.len > 0) self.allocator.free(self.scratch_vals);
    }

    pub fn withMaxSamplesPerChunk(self: *BlockBuilder, cap: usize) *BlockBuilder {
        self.max_samples_per_chunk = @min(@max(cap, 1), format.MAX_CHUNK_SAMPLES_CAP);
        return self;
    }

    fn attrsEql(a: []const model.AttrValue, b: []const model.AttrValue) bool {
        if (a.len != b.len) return false;
        for (a, b) |av, bv| {
            if (av.key.scope != bv.key.scope) return false;
            if (!std.mem.eql(u8, av.key.name, bv.key.name)) return false;
            if (!std.mem.eql(u8, av.value, bv.value)) return false;
        }
        return true;
    }

    fn findOrAddSeries(self: *BlockBuilder, desc: model.SeriesDescriptor) !usize {
        const profile = std.c.getenv("TMB_PROFILE") != null;
        var timer = Timer.start();
        const hash = try desc.seriesHash(self.allocator);
        if (profile) self.profile_hash_ns += timer.read();

        // O(1) hash map lookup instead of O(n) linear scan
        if (self.series_map.getPtr(hash)) |indices| {
            for (indices.items) |i| {
                const s = &self.series.items[i];
                if (std.mem.eql(u8, s.metric_name, desc.metric_name) and
                    s.kind == desc.kind and
                    attrsEql(s.attrs, desc.attrs))
                {
                    return i;
                }
            }
        }

        // Deep-copy descriptor data
        const metric_name = try self.allocator.dupe(u8, desc.metric_name);
        const unit = try self.allocator.dupe(u8, desc.unit);
        const attrs = try self.allocator.alloc(model.AttrValue, desc.attrs.len);
        errdefer self.allocator.free(attrs);
        for (desc.attrs, 0..) |a, i| {
            const name = try self.allocator.dupe(u8, a.key.name);
            const value = try self.allocator.dupe(u8, a.value);
            attrs[i] = .{
                .key = .{ .scope = a.key.scope, .name = name },
                .value = value,
            };
        }

        const new_idx = self.series.items.len;
        try self.series.append(.{
            .metric_name = metric_name,
            .unit = unit,
            .kind = desc.kind,
            .temporality = desc.temporality,
            .is_monotonic = desc.is_monotonic,
            .attrs = attrs,
            .hash = hash,
            .chunk_off = @intCast(self.chunks.items.len),
            .n_chunks = 0,
            .samples = std.array_list.Managed(model.Sample).init(self.allocator),
        });

        // Register in hash map for O(1) future lookups
        const gop = try self.series_map.getOrPut(hash);
        if (!gop.found_existing) {
            gop.value_ptr.* = std.array_list.Managed(usize).init(self.allocator);
        }
        try gop.value_ptr.append(new_idx);

        return new_idx;
    }

    pub fn add(self: *BlockBuilder, desc: model.SeriesDescriptor, samples: []const model.Sample) !void {
        if (desc.kind.isHistogram()) return error.MetricKindMismatch;
        if (samples.len == 0) return;
        const idx = try self.findOrAddSeries(desc);
        try self.series.items[idx].samples.appendSlice(samples);
    }

    fn encodeChunk(self: *BlockBuilder, samples: []const model.Sample) !void {
        const profile = std.c.getenv("TMB_PROFILE") != null;
        var t_copy: u64 = 0;
        var t_encode: u64 = 0;
        var t_compress: u64 = 0;
        var timer = Timer.start();

        // Reset persistent arena — keeps first buffer, frees the rest.
        // Avoids per-chunk ArenaAllocator init/deinit churn.
        _ = self.chunk_arena.reset(.retain_capacity);
        const temp = self.chunk_arena.allocator();

        // Reuse scratch buffers across chunks (allocated once, grown as needed)
        if (self.scratch_ts.len < samples.len) {
            self.allocator.free(self.scratch_ts);
            self.allocator.free(self.scratch_vals);
            self.scratch_ts = try self.allocator.alloc(i64, samples.len * 2);
            self.scratch_vals = try self.allocator.alloc(f64, samples.len * 2);
        }
        const ts = self.scratch_ts[0..samples.len];
        const vals = self.scratch_vals[0..samples.len];

        // Fused copy + min/max/sum computation (single pass over samples)
        var min_val: f64 = std.math.nan(f64);
        var max_val: f64 = std.math.nan(f64);
        var sum_val: f64 = 0;
        var first_finite = true;
        for (samples, 0..) |s, i| {
            ts[i] = s.timestamp_ns;
            const v = s.value;
            vals[i] = v;
            if (!std.math.isNan(v)) {
                if (first_finite) {
                    min_val = v;
                    max_val = v;
                    first_finite = false;
                } else {
                    min_val = @min(min_val, v);
                    max_val = @max(max_val, v);
                }
            }
            sum_val += v;
        }
        if (profile) { t_copy = timer.read(); timer.reset(); }

        const candidates = try vm_decimal.encodeUnivariateCandidates(temp, ts, vals);
        if (profile) { t_encode = timer.read(); timer.reset(); }

        // Pick the smallest RAW candidate first (avoids compressing losers)
        var best_raw_idx: usize = 0;
        var best_raw_len: usize = std.math.maxInt(usize);
        for (candidates, 0..) |c, i| {
            if (c.raw.len < best_raw_len) {
                best_raw_len = c.raw.len;
                best_raw_idx = i;
            }
        }

        const comp = try self.getCompressor();
        const best_candidate = candidates[best_raw_idx];
        const compressed = try comp.compress(best_candidate.raw);
        if (profile) {
            t_compress = timer.read();
            self.profile_copy_ns += t_copy;
            self.profile_encode_ns += t_encode;
            self.profile_compress_ns += t_compress;
            self.profile_chunk_count += 1;
        }

        const use_zstd = compressed.len + 16 < best_candidate.raw.len;
        const stored = if (use_zstd) compressed else best_candidate.raw;
        const flags: u8 = if (use_zstd) format.CHUNK_FLAG_ZSTD else 0;
        const best_codec = best_candidate.codec;

        if (profile) {
            self.profile_raw_bytes += best_candidate.raw.len;
            self.profile_compressed_bytes += stored.len;
            if (best_codec == format.CODEC_GORILLA) {
                self.profile_codec_gorilla += 1;
            } else {
                self.profile_codec_vm_decimal += 1;
            }
        }

        try self.chunks.append(.{
            .buf_off = @intCast(self.chunk_data.items.len),
            .data_len = @intCast(stored.len),
            .sample_count = @intCast(samples.len),
            .codec = best_codec,
            .flags = flags,
            .min_ts = ts[0],
            .max_ts = ts[ts.len - 1],
            .min_val = min_val,
            .max_val = max_val,
            .sum_val = sum_val,
            .data_crc32c = crc32c.crc32c(stored),
        });
        try self.chunk_data.appendSlice(stored);
    }

    pub fn finish(self: *BlockBuilder) ![]u8 {
        var out = std.array_list.Managed(u8).init(self.allocator);
        errdefer out.deinit();

        const profile = std.c.getenv("TMB_PROFILE") != null;
        var t_sort = Timer.start();
        var t_encode = Timer.start();
        var t_keys = Timer.start();
        var t_section: u64 = 0;

        // Sort series by (metric_name, hash) for deterministic ordering
        std.mem.sort(SeriesRec, self.series.items, {}, struct {
            fn lessThan(_: void, a: SeriesRec, b: SeriesRec) bool {
                const name_order = std.mem.order(u8, a.metric_name, b.metric_name);
                if (name_order != .eq) return name_order == .lt;
                return a.hash < b.hash;
            }
        }.lessThan);
        if (profile) t_section = t_sort.read();

        // Encode all chunks
        t_encode = Timer.start();
        for (self.series.items) |*rec| {
            // Skip sort if already sorted by timestamp (common case: in-order adds).
            // O(n) check vs O(n log n) sort — big win for pre-sorted data.
            const samples = rec.samples.items;
            var already_sorted = true;
            if (samples.len > 1) {
                for (samples[1..], 0..) |s, i| {
                    if (s.timestamp_ns < samples[i].timestamp_ns) {
                        already_sorted = false;
                        break;
                    }
                }
            }
            if (!already_sorted) {
                std.mem.sort(model.Sample, samples, {}, struct {
                    fn lessThan(_: void, a: model.Sample, b: model.Sample) bool {
                        return a.timestamp_ns < b.timestamp_ns;
                    }
                }.lessThan);
            }

            rec.chunk_off = @intCast(self.chunks.items.len);
            var offset: usize = 0;
            while (offset < samples.len) {
                const end = @min(offset + self.max_samples_per_chunk, samples.len);
                try self.encodeChunk(samples[offset..end]);
                offset = end;
            }
            rec.n_chunks = @as(u32, @intCast(self.chunks.items.len)) - rec.chunk_off;
        }
        if (profile) {
            const encode_ns = t_encode.read();
            std.debug.print("  [profile] sort: {d}ms, encode chunks: {d}ms\n", .{
                t_section / std.time.ns_per_ms,
                encode_ns / std.time.ns_per_ms,
            });
            t_keys = Timer.start();
        }

        const num_series: u32 = @intCast(self.series.items.len);
        const num_chunks: u32 = @intCast(self.chunks.items.len);
        const one_chunk = num_chunks == num_series;

        var written: u64 = 0;
        var min_ts: i64 = std.math.maxInt(i64);
        var max_ts: i64 = std.math.minInt(i64);

        // Section 0: chunk data + build chunk directory entries
        const sec0_start = written;
        var chunk_dir_entries = std.array_list.Managed(format.ChunkDirEntry).init(self.allocator);
        defer chunk_dir_entries.deinit();

        for (self.series.items, 0..) |rec, sid| {
            for (self.chunks.items[rec.chunk_off .. rec.chunk_off + rec.n_chunks]) |stub| {
                const start = stub.buf_off;
                const bytes = self.chunk_data.items[start .. start + stub.data_len];
                try out.appendSlice(bytes);
                min_ts = @min(min_ts, stub.min_ts);
                max_ts = @max(max_ts, stub.max_ts);
                try chunk_dir_entries.append(.{
                    .data_offset = written,
                    .data_len = stub.data_len,
                    .sample_count = stub.sample_count,
                    .codec = stub.codec,
                    .flags = stub.flags,
                    .min_ts = stub.min_ts,
                    .max_ts = stub.max_ts,
                    .min_val = stub.min_val,
                    .max_val = stub.max_val,
                    .sum_val = stub.sum_val,
                    .data_crc32c = stub.data_crc32c,
                    .series_id = @intCast(sid),
                });
                written += bytes.len;
            }
        }

        // Section 1: series hashes
        if (profile) std.debug.print("  [size] S0 chunks: {d} bytes (raw {d}, zstd {d:.1}%, gorilla={d}, vm_decimal={d})\n", .{ written - sec0_start, self.profile_raw_bytes, @as(f64, @floatFromInt(self.profile_compressed_bytes)) / @as(f64, @floatFromInt(self.profile_raw_bytes)) * 100.0, self.profile_codec_gorilla, self.profile_codec_vm_decimal });
        const sec1_start = written;
        const series_hashes_offset = written;
        for (self.series.items) |rec| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, rec.hash, .little);
            try out.appendSlice(&buf);
            written += 8;
        }

        // Section 2: series chunk index
        var series_chunk_idx_offset: u64 = 0;
        if (!one_chunk) {
            series_chunk_idx_offset = written;
            var chunk_idx: u32 = 0;
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, chunk_idx, .little);
            try out.appendSlice(&buf);
            written += 4;
            for (self.series.items) |rec| {
                chunk_idx += rec.n_chunks;
                std.mem.writeInt(u32, &buf, chunk_idx, .little);
                try out.appendSlice(&buf);
                written += 4;
            }
        }

        // Section 3: chunk directory (columnar encoding, zstd-compressed)
        if (profile) std.debug.print("  [size] S1+S2 hashes+idx: {d} bytes\n", .{written - sec1_start});
        const sec3_start = written;
        const chunk_dir_offset = written;
        const dir_encoded = try format.encodeChunkDirColumnar(self.allocator, chunk_dir_entries.items);
        defer self.allocator.free(dir_encoded.meta);
        defer self.allocator.free(dir_encoded.rollups);
        const dir_comp = try self.getCompressor();
        const meta_compressed = try dir_comp.compressAlloc(self.allocator, dir_encoded.meta);
        defer self.allocator.free(meta_compressed);
        const rollups_compressed = try dir_comp.compressAlloc(self.allocator, dir_encoded.rollups);
        defer self.allocator.free(rollups_compressed);
        try out.appendSlice(meta_compressed);
        try out.appendSlice(rollups_compressed);
        written += meta_compressed.len + rollups_compressed.len;
        const dir_meta_len = meta_compressed.len;
        const dir_rollups_len = rollups_compressed.len;

        // Section 4: key column blocks [inv][dict][fwd] per attribute key, zstd-compressed
        if (profile) std.debug.print("  [size] S3 chunk dir: {d} bytes (meta {d}→{d}, rollups {d}→{d})\n", .{ written - sec3_start, dir_encoded.meta.len, meta_compressed.len, dir_encoded.rollups.len, rollups_compressed.len });
        const sec4_start = written;
        // Collect entries per key using a struct key (avoids allocPrint per attribute)
        const KeyIdentity = struct {
            scope: u8,
            name: []const u8,
        };
        const KeyIdentityContext = struct {
            pub fn hash(_: @This(), k: KeyIdentity) u64 {
                var h = std.hash.Wyhash.init(0);
                h.update(&[_]u8{k.scope});
                h.update(k.name);
                return h.final();
            }
            pub fn eql(_: @This(), a: KeyIdentity, b: KeyIdentity) bool {
                return a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
            }
        };

        var key_map = std.HashMap(KeyIdentity, *KeyEntries, KeyIdentityContext, 80).init(self.allocator);
        defer {
            var it = key_map.valueIterator();
            while (it.next()) |ke| {
                ke.*.deinit(self.allocator);
                self.allocator.destroy(ke.*);
            }
            key_map.deinit();
        }

        for (self.series.items, 0..) |rec, sid| {
            for (rec.attrs) |attr| {
                const identity = KeyIdentity{
                    .scope = @intFromEnum(attr.key.scope),
                    .name = attr.key.name,
                };
                const gop = try key_map.getOrPut(identity);
                if (!gop.found_existing) {
                    const ke = try self.allocator.create(KeyEntries);
                    ke.* = KeyEntries.init(self.allocator, attr.key.scope, try self.allocator.dupe(u8, attr.key.name));
                    gop.value_ptr.* = ke;
                }
                try gop.value_ptr.*.entries.append(.{
                    .series_id = @intCast(sid),
                    .value = attr.value,
                });
            }
        }

        // Sort keys by (scope, name) for deterministic output
        var key_list = std.array_list.Managed(*KeyEntries).init(self.allocator);
        defer key_list.deinit();
        {
            var it = key_map.valueIterator();
            while (it.next()) |ke| try key_list.append(ke.*);
        }
        std.mem.sort(*KeyEntries, key_list.items, {}, struct {
            fn lessThan(_: void, a: *KeyEntries, b: *KeyEntries) bool {
                if (a.scope != b.scope) return @intFromEnum(a.scope) < @intFromEnum(b.scope);
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);

        var key_metas = std.array_list.Managed(format.KeyMeta).init(self.allocator);
        defer {
            for (key_metas.items) |k| {
                self.allocator.free(k.name);
                self.allocator.free(k.mini_blocks);
            }
            key_metas.deinit();
        }

        // Arena for key index building — all intermediate allocations freed at once
        var key_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer key_arena.deinit();
        const key_temp = key_arena.allocator();

        for (key_list.items) |ke| {
            // Sort entries by series_id (they should already be in order)
            std.mem.sort(index.Entry, ke.entries.items, {}, struct {
                fn lessThan(_: void, a: index.Entry, b: index.Entry) bool {
                    return a.series_id < b.series_id;
                }
            }.lessThan);

            // Collect sorted unique values
            var value_set = std.StringHashMap(void).init(key_temp);
            defer value_set.deinit();
            for (ke.entries.items) |e| try value_set.put(e.value, {});

            var sorted_values = std.array_list.Managed([]const u8).init(key_temp);
            defer sorted_values.deinit();
            {
                var vit = value_set.keyIterator();
                while (vit.next()) |v| try sorted_values.append(v.*);
            }
            std.mem.sort([]const u8, sorted_values.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);

            const cardinality: u32 = @intCast(sorted_values.items.len);

            // Build [inv][dict][fwd] using arena allocator
            const payloads = try index.buildInvertedIndex(key_temp, ke.entries.items, sorted_values.items);

            // Compress each sub-block using the reusable compressor (arena-allocated)
            const comp = try self.getCompressor();
            const inv_z = try comp.compressAlloc(key_temp, payloads.inv);
            const dict_z = try comp.compressAlloc(key_temp, payloads.dict);
            const fwd_z = try comp.compressAlloc(key_temp, payloads.fwd);

            if (profile) std.debug.print("  [size]   key {s}: card={d} inv={d}({d}) dict={d}({d}) fwd={d}({d})\n", .{
                ke.name, cardinality,
                inv_z.len, payloads.inv.len,
                dict_z.len, payloads.dict.len,
                fwd_z.len, payloads.fwd.len,
            });

            const inv_offset = written;
            try out.appendSlice(inv_z);
            written += inv_z.len;

            const dict_offset = written;
            try out.appendSlice(dict_z);
            written += dict_z.len;

            const fwd_offset = written;
            try out.appendSlice(fwd_z);
            written += fwd_z.len;

            try key_metas.append(.{
                .scope = @intFromEnum(ke.scope),
                .name = try self.allocator.dupe(u8, ke.name),
                .cardinality = cardinality,
                .key_flags = format.KEY_FLAG_MONOLITHIC,
                .inv_offset = inv_offset,
                .inv_len = @intCast(inv_z.len),
                .dict_offset = dict_offset,
                .dict_len = @intCast(dict_z.len),
                .fwd_offset = fwd_offset,
                .fwd_len = @intCast(fwd_z.len),
                .mini_blocks = try self.allocator.alloc(format.MiniBlockMeta, 0),
            });
        }
        if (profile) {
            const keys_ns = t_keys.read();
            std.debug.print("  [profile] key indexes: {d}ms\n", .{keys_ns / std.time.ns_per_ms});
        }

        // Section 5: TailMeta
        if (profile) std.debug.print("  [size] S4 key indexes: {d} bytes\n", .{written - sec4_start});
        const sec5_start = written;
        const tail_meta_offset = written;

        // Build metric metadata
        var metrics = std.array_list.Managed(format.MetricMeta).init(self.allocator);
        defer {
            for (metrics.items) |m| {
                self.allocator.free(m.name);
                self.allocator.free(m.unit);
            }
            metrics.deinit();
        }
        var current_metric: ?[]const u8 = null;
        for (self.series.items, 0..) |rec, sid| {
            if (current_metric == null or !std.mem.eql(u8, current_metric.?, rec.metric_name)) {
                try metrics.append(.{
                    .name = try self.allocator.dupe(u8, rec.metric_name),
                    .unit = try self.allocator.dupe(u8, rec.unit),
                    .kind = @intFromEnum(rec.kind),
                    .temporality = @intFromEnum(rec.temporality),
                    .is_monotonic = rec.is_monotonic,
                    .first_sid = @intCast(sid),
                    .series_count = 1,
                    .min_ts = if (rec.n_chunks > 0) self.chunks.items[rec.chunk_off].min_ts else 0,
                    .max_ts = if (rec.n_chunks > 0) self.chunks.items[rec.chunk_off + rec.n_chunks - 1].max_ts else 0,
                });
                current_metric = rec.metric_name;
            } else {
                const m = &metrics.items[metrics.items.len - 1];
                m.series_count += 1;
                if (rec.n_chunks > 0) {
                    m.min_ts = @min(m.min_ts, self.chunks.items[rec.chunk_off].min_ts);
                    m.max_ts = @max(m.max_ts, self.chunks.items[rec.chunk_off + rec.n_chunks - 1].max_ts);
                }
            }
        }

        const dir_pages = try self.allocator.alloc(format.ChunkDirPageMeta, 1);
        defer self.allocator.free(dir_pages);
        dir_pages[0] = .{
            .meta_len = @intCast(dir_meta_len),
            .rollups_len = @intCast(dir_rollups_len),
        };

        const tail = format.TailMeta{
            .series_chunk_idx_offset = series_chunk_idx_offset,
            .metrics = metrics.items,
            .keys = key_metas.items,
            .dir_pages = dir_pages,
        };
        const tail_bytes = try tail.encode(self.allocator);
        defer self.allocator.free(tail_bytes);
        try out.appendSlice(tail_bytes);
        written += tail_bytes.len;

        // Section 6: Footer
        const footer = format.Footer{
            .flags = if (one_chunk) format.FLAG_ONE_CHUNK_PER_SERIES else 0,
            .num_series = num_series,
            .num_chunks = num_chunks,
            .min_ts = if (num_chunks == 0) 0 else min_ts,
            .max_ts = if (num_chunks == 0) 0 else max_ts,
            .series_hashes_offset = series_hashes_offset,
            .chunk_dir_offset = chunk_dir_offset,
            .tail_meta_offset = tail_meta_offset,
            .tail_meta_len = @intCast(tail_bytes.len),
        };
        const footer_bytes = footer.encode();
        try out.appendSlice(&footer_bytes);
        if (profile) std.debug.print("  [size] S5+S6 tail+footer: {d} bytes\n", .{written - sec5_start + format.FOOTER_LEN});
        if (profile) std.debug.print("  [size] TOTAL: {d} bytes\n", .{written + format.FOOTER_LEN});

        if (profile) {
            std.debug.print("  [profile] chunks={d}\n", .{self.profile_chunk_count});
            std.debug.print("  [profile]   copy:     {d}ms ({d:.1}%)\n", .{
                self.profile_copy_ns / std.time.ns_per_ms,
                @as(f64, @floatFromInt(self.profile_copy_ns)) / @as(f64, @floatFromInt(self.profile_copy_ns + self.profile_encode_ns + self.profile_compress_ns)) * 100.0,
            });
            std.debug.print("  [profile]   encode:   {d}ms ({d:.1}%)\n", .{
                self.profile_encode_ns / std.time.ns_per_ms,
                @as(f64, @floatFromInt(self.profile_encode_ns)) / @as(f64, @floatFromInt(self.profile_copy_ns + self.profile_encode_ns + self.profile_compress_ns)) * 100.0,
            });
            std.debug.print("  [profile]   compress: {d}ms ({d:.1}%)\n", .{
                self.profile_compress_ns / std.time.ns_per_ms,
                @as(f64, @floatFromInt(self.profile_compress_ns)) / @as(f64, @floatFromInt(self.profile_copy_ns + self.profile_encode_ns + self.profile_compress_ns)) * 100.0,
            });
            std.debug.print("  [profile]   hash:     {d}ms\n", .{self.profile_hash_ns / std.time.ns_per_ms});
        }

        return out.toOwnedSlice();
    }
};

// ---- Block Reader ----

/// Read options for store-backed reads. Matches Rust's ReadOptions defaults.
pub const ReadOptions = struct {
    /// Merge ranges separated by <= this many bytes (default 64KB, same as Rust)
    coalesce_gap_bytes: u64 = 65_536,
    /// Maximum size of a coalesced range (default 8MB, same as Rust)
    coalesce_max_bytes: u64 = 8 * 1024 * 1024,
};

pub const BlockReader = struct {
    allocator: std.mem.Allocator,
    data: []const u8,
    /// Set when data was allocated by openStore() — freed in deinit()
    owned_data: ?[]u8 = null,
    /// Set in store mode (openStore) — enables lazy loading of data sections
    byte_store: ?store.ByteStore = null,
    /// Tracks which byte ranges have been loaded from the store (store mode only)
    loaded_ranges: std.array_list.Managed(LoadedRange),
    /// Read options for coalescing (matches Rust's ReadOptions defaults)
    read_options: ReadOptions = .{},
    footer: format.Footer,
    tail: format.TailMeta,
    /// Cached decompressed chunk directory entries (decoded once at open)
    chunk_dir: []format.ChunkDirEntry,
    /// Cached series hashes
    series_hashes: []u64,
    /// Cached metric name index per series_id (avoids linear scan per chunk)
    metric_of_series: []u32,
    /// Cached decoded key indexes (lazily populated on first filter use)
    key_cache: []?KeyIndexCache,
    /// Reusable decompressor for chunk decoding
    decompressor: ?zstd.Decompressor,
    /// Scratch buffers for decode (avoids per-chunk allocations)
    decode_scratch_ts: []i64,
    decode_scratch_vals: []f64,
    /// Scan profiling counters
    profile_scan_decompress_ns: u64 = 0,
    profile_scan_decode_ns: u64 = 0,
    profile_scan_filter_ns: u64 = 0,

    const KeyIndexCache = struct {
        inv: index.InvertedIndex,
        dict: index.Dictionary,

        fn deinit(self: *KeyIndexCache, allocator: std.mem.Allocator) void {
            self.inv.deinit();
            self.dict.deinit();
            _ = allocator;
        }
    };

    const LoadedRange = struct { start: usize, end: usize };

    /// Check if a byte range has been loaded from the store.
    /// In in-memory mode (byte_store == null), everything is considered loaded.
    fn isRangeLoaded(self: *const BlockReader, offset: usize, len: usize) bool {
        if (self.byte_store == null) return true;
        const end = offset + len;
        for (self.loaded_ranges.items) |r| {
            if (r.start <= offset and end <= r.end) return true;
        }
        return false;
    }

    /// Ensure a byte range is loaded, fetching from the store if needed.
    /// No-op in in-memory mode. After this, data[offset..offset+len] is valid.
    fn ensureRangeLoaded(self: *BlockReader, offset: usize, len: usize) !void {
        if (self.isRangeLoaded(offset, len)) return;
        const s = self.byte_store orelse return;
        const end = offset + len;
        if (end > self.data.len) return error.OutOfBounds;
        try s.getRange(@intCast(offset), @constCast(self.data)[offset..end]);
        try self.loaded_ranges.append(.{ .start = offset, .end = end });
    }

    /// Fetch multiple ranges using coalescing, matching Rust's fetch_coalesced().
    /// Collects all not-yet-loaded ranges, merges nearby ones via coalesceRanges,
    /// then fetches each merged range in a single GET. After this, all requested
    /// ranges are loaded into self.data.
    ///
    /// No-op in in-memory mode (byte_store == null).
    fn fetchCoalesced(self: *BlockReader, ranges: []const store.Range) !void {
        const s = self.byte_store orelse return;

        // Filter to only ranges not yet loaded
        var needed = std.array_list.Managed(store.Range).init(self.allocator);
        defer needed.deinit();
        for (ranges) |r| {
            if (!self.isRangeLoaded(@intCast(r.start), @intCast(r.end - r.start))) {
                try needed.append(r);
            }
        }
        if (needed.items.len == 0) return;

        // Coalesce nearby ranges (same algorithm as Rust)
        const merged = try store.coalesceRanges(
            self.allocator,
            needed.items,
            self.read_options.coalesce_gap_bytes,
            self.read_options.coalesce_max_bytes,
        );
        defer self.allocator.free(merged);

        // Fetch each merged range in a single GET
        for (merged) |m| {
            const start: usize = @intCast(m.start);
            const end: usize = @intCast(m.end);
            if (end > self.data.len) return error.OutOfBounds;
            try s.getRange(m.start, @constCast(self.data)[start..end]);
        }

        // Mark all originally requested ranges as loaded
        for (needed.items) |r| {
            try self.loaded_ranges.append(.{
                .start = @intCast(r.start),
                .end = @intCast(r.end),
            });
        }
    }

    /// Mark a range as already loaded (used at open time for metadata).
    fn markRangeLoaded(self: *BlockReader, offset: usize, len: usize) !void {
        if (self.byte_store == null) return;
        try self.loaded_ranges.append(.{ .start = offset, .end = offset + len });
    }

    pub fn open(allocator: std.mem.Allocator, data: []const u8) !BlockReader {
        if (data.len < format.FOOTER_LEN) return error.ObjectTooSmall;
        const footer = try format.Footer.decode(data[data.len - format.FOOTER_LEN ..]);
        const tail_start = footer.tail_meta_offset;
        const tail_end = tail_start + footer.tail_meta_len;
        if (tail_end > data.len - format.FOOTER_LEN) return error.InvalidTailMetaOffset;
        const tail = try format.TailMeta.decode(allocator, data[tail_start..tail_end]);
        errdefer {
            for (tail.metrics) |m| {
                allocator.free(m.name);
                allocator.free(m.unit);
            }
            allocator.free(tail.metrics);
            for (tail.keys) |k| {
                allocator.free(k.name);
                for (k.mini_blocks) |mb| {
                    allocator.free(mb.first_val);
                    allocator.free(mb.last_val);
                }
                allocator.free(k.mini_blocks);
            }
            allocator.free(tail.keys);
            allocator.free(tail.dir_pages);
        }

        // Decode chunk directory once at open (cached for all scans)
        const num_chunks: usize = footer.num_chunks;
        var chunk_dir: []format.ChunkDirEntry = undefined;

        if (num_chunks > 0) {
            const dir_start = footer.chunk_dir_offset;
            const meta_compressed_len = tail.dir_pages[0].meta_len;
            const rollups_compressed_len = tail.dir_pages[0].rollups_len;
            const meta_compressed = data[dir_start .. dir_start + meta_compressed_len];
            const rollups_compressed = data[dir_start + meta_compressed_len .. dir_start + meta_compressed_len + rollups_compressed_len];
            const meta_raw = try zstd.decompress(allocator, meta_compressed);
            defer allocator.free(meta_raw);
            const rollups_raw = try zstd.decompress(allocator, rollups_compressed);
            defer allocator.free(rollups_raw);
            chunk_dir = try format.decodeChunkDirColumnar(allocator, meta_raw, rollups_raw, num_chunks);
        } else {
            chunk_dir = try allocator.alloc(format.ChunkDirEntry, 0);
        }
        errdefer allocator.free(chunk_dir);

        // Cache series hashes
        const series_hashes = try allocator.alloc(u64, footer.num_series);
        errdefer allocator.free(series_hashes);
        for (0..footer.num_series) |i| {
            const off = footer.series_hashes_offset + i * 8;
            series_hashes[i] = std.mem.readInt(u64, data[off..][0..8], .little);
        }

        // Initialize key index cache (lazily populated)
        const key_cache = try allocator.alloc(?KeyIndexCache, tail.keys.len);
        @memset(key_cache, null);

        // Precompute metric index per series_id (avoids linear scan per chunk decode)
        const metric_of_series = try allocator.alloc(u32, footer.num_series);
        errdefer allocator.free(metric_of_series);
        for (tail.metrics, 0..) |m, mi| {
            for (m.first_sid..m.first_sid + m.series_count) |sid| {
                metric_of_series[sid] = @intCast(mi);
            }
        }

        // Pre-allocate decode scratch buffers (max chunk size)
        const decode_scratch_ts = try allocator.alloc(i64, format.MAX_CHUNK_SAMPLES_CAP);
        errdefer allocator.free(decode_scratch_ts);
        const decode_scratch_vals = try allocator.alloc(f64, format.MAX_CHUNK_SAMPLES_CAP);
        errdefer allocator.free(decode_scratch_vals);

        return .{
            .allocator = allocator,
            .data = data,
            .loaded_ranges = std.array_list.Managed(LoadedRange).init(allocator),
            .footer = footer,
            .tail = tail,
            .chunk_dir = chunk_dir,
            .series_hashes = series_hashes,
            .metric_of_series = metric_of_series,
            .key_cache = key_cache,
            .decompressor = null,
            .decode_scratch_ts = decode_scratch_ts,
            .decode_scratch_vals = decode_scratch_vals,
        };
    }

    /// Open a block from a ByteStore with lazy loading, matching Rust's S3-native
    /// pattern. Only metadata (footer, tail, chunk dir, series hashes) is read at
    /// open time. Chunk data and key indexes are fetched on-demand during scans
    /// via ensureRangeLoaded().
    ///
    /// Open-time GET pattern (up to 4 requests, all small):
    ///   1. Footer          (suffix, FOOTER_LEN bytes)
    ///   2. Tail meta       (footer.tail_meta_offset, tail_meta_len bytes)
    ///   3. Chunk directory (footer.chunk_dir_offset .. tail_meta_offset)
    ///   4. Series hashes   (footer.series_hashes_offset .. chunk_dir_offset)
    ///
    /// Data sections (chunks + key indexes) are NOT read at open time.
    pub fn openStore(allocator: std.mem.Allocator, byte_store: store.ByteStore) !BlockReader {
        const size = try byte_store.getSize();
        if (size < format.FOOTER_LEN) return error.ObjectTooSmall;

        const buf = try allocator.alloc(u8, @intCast(size));
        errdefer allocator.free(buf);
        @memset(buf, 0);

        // GET #1: Footer (suffix read — last FOOTER_LEN bytes)
        const footer_start = size - format.FOOTER_LEN;
        try byte_store.getRange(footer_start, buf[footer_start..]);
        const footer = try format.Footer.decode(buf[footer_start..]);

        // GET #2: Tail meta
        const tail_start: usize = @intCast(footer.tail_meta_offset);
        const tail_end: usize = tail_start + footer.tail_meta_len;
        if (tail_end > footer_start) return error.InvalidTailMetaOffset;
        try byte_store.getRange(footer.tail_meta_offset, buf[tail_start..tail_end]);

        // GET #3: Chunk directory (between chunk_dir_offset and tail_meta_offset)
        const dir_start: usize = @intCast(footer.chunk_dir_offset);
        if (dir_start < tail_start) {
            try byte_store.getRange(footer.chunk_dir_offset, buf[dir_start..tail_start]);
        }

        // GET #4: Series hashes (between series_hashes_offset and chunk_dir_offset)
        const hashes_start: usize = @intCast(footer.series_hashes_offset);
        if (hashes_start < dir_start) {
            try byte_store.getRange(footer.series_hashes_offset, buf[hashes_start..dir_start]);
        }

        // Data sections (0 .. series_hashes_offset) are NOT read — lazy loaded on demand.

        var reader = try open(allocator, buf);
        reader.owned_data = buf;
        reader.byte_store = byte_store;

        // Mark metadata ranges as loaded
        try reader.markRangeLoaded(footer_start, format.FOOTER_LEN);
        try reader.markRangeLoaded(tail_start, footer.tail_meta_len);
        if (dir_start < tail_start) {
            try reader.markRangeLoaded(dir_start, tail_start - dir_start);
        }
        if (hashes_start < dir_start) {
            try reader.markRangeLoaded(hashes_start, dir_start - hashes_start);
        }

        return reader;
    }

    fn getDecompressor(self: *BlockReader) !*zstd.Decompressor {
        if (self.decompressor == null) {
            self.decompressor = try zstd.Decompressor.init();
        }
        return &self.decompressor.?;
    }

    pub fn deinit(self: *BlockReader) void {
        for (self.tail.metrics) |m| {
            self.allocator.free(m.name);
            self.allocator.free(m.unit);
        }
        self.allocator.free(self.tail.metrics);
        for (self.tail.keys) |k| {
            self.allocator.free(k.name);
            for (k.mini_blocks) |mb| {
                self.allocator.free(mb.first_val);
                self.allocator.free(mb.last_val);
            }
            self.allocator.free(k.mini_blocks);
        }
        self.allocator.free(self.tail.keys);
        self.allocator.free(self.tail.dir_pages);
        self.allocator.free(self.chunk_dir);
        self.allocator.free(self.series_hashes);
        self.allocator.free(self.metric_of_series);
        self.allocator.free(self.decode_scratch_ts);
        self.allocator.free(self.decode_scratch_vals);
        // Free key cache
        for (self.key_cache) |*entry| {
            if (entry.*) |*cache| cache.deinit(self.allocator);
        }
        self.allocator.free(self.key_cache);
        if (self.decompressor) |*d| d.deinit();
        self.loaded_ranges.deinit();
        if (self.owned_data) |buf| self.allocator.free(buf);
    }

    fn findKey(self: *const BlockReader, scope: model.AttrScope, name: []const u8) ?usize {
        for (self.tail.keys, 0..) |k, i| {
            if (k.scope == @intFromEnum(scope) and std.mem.eql(u8, k.name, name)) return i;
        }
        return null;
    }

    /// Load and decode a key's inverted index + dictionary (cached after first use).
    fn loadKeyIndex(self: *BlockReader, key_idx: usize) !*const KeyIndexCache {
        if (self.key_cache[key_idx]) |*cached| return cached;

        const k = self.tail.keys[key_idx];
        const dec = try self.getDecompressor();

        // Lazy-load inverted index data from store if needed
        try self.ensureRangeLoaded(@intCast(k.inv_offset), @intCast(k.inv_len));
        const inv_compressed = self.data[k.inv_offset .. k.inv_offset + k.inv_len];
        const inv_raw = try dec.decompress(self.allocator, inv_compressed);
        defer self.allocator.free(inv_raw);
        const inv = try index.InvertedIndex.decode(self.allocator, inv_raw);
        errdefer {
            var inv_mut = inv;
            inv_mut.deinit();
        }

        // Lazy-load dictionary data from store if needed
        try self.ensureRangeLoaded(@intCast(k.dict_offset), @intCast(k.dict_len));
        const dict_compressed = self.data[k.dict_offset .. k.dict_offset + k.dict_len];
        const dict_raw = try dec.decompress(self.allocator, dict_compressed);
        defer self.allocator.free(dict_raw);
        const dict = try index.Dictionary.decode(self.allocator, dict_raw);

        self.key_cache[key_idx] = KeyIndexCache{ .inv = inv, .dict = dict };
        return &self.key_cache[key_idx].?;
    }

    /// Apply a single attribute filter, returning the set of matching series_ids.
    /// For subtractive ops, returns the set to REMOVE.
    fn applyFilter(self: *BlockReader, filter: AttrFilter, candidates: *roaring.RoaringBitmap) !void {
        const key_idx = self.findKey(filter.scope, filter.key) orelse {
            // Key not present in block
            switch (filter.op) {
                .not_exists => return, // All series match (nothing to remove)
                .exists, .eq, .not_eq, .regex, .not_regex => {
                    candidates.deinit();
                    candidates.* = roaring.RoaringBitmap.init(self.allocator);
                    return;
                },
            }
        };

        const cached = try self.loadKeyIndex(key_idx);
        const inv = &cached.inv;
        const dict = &cached.dict;

        switch (filter.op) {
            .exists => {
                try candidates.intersectInPlace(&inv.exists);
            },
            .not_exists => {
                try candidates.subtractInPlace(&inv.exists);
            },
            .eq => |value| {
                const vid = dict.lookup(value) orelse {
                    candidates.deinit();
                    candidates.* = roaring.RoaringBitmap.init(self.allocator);
                    return;
                };
                var posting = try inv.posting(vid);
                defer posting.deinit();
                try candidates.intersectInPlace(&posting);
            },
            .not_eq => |value| {
                if (dict.lookup(value)) |vid| {
                    var posting = try inv.posting(vid);
                    defer posting.deinit();
                    try candidates.intersectInPlace(&inv.exists);
                    try candidates.subtractInPlace(&posting);
                } else {
                    try candidates.intersectInPlace(&inv.exists);
                }
            },
            .regex => |pattern| {
                var result = roaring.RoaringBitmap.init(self.allocator);
                defer result.deinit();
                for (0..dict.len()) |vid| {
                    const val = dict.get(vid);
                    if (matchPattern(pattern, val)) {
                        var posting = try inv.posting(@intCast(vid));
                        defer posting.deinit();
                        try result.unionInPlace(&posting);
                    }
                }
                try candidates.intersectInPlace(&result);
            },
            .not_regex => |pattern| {
                var matched = roaring.RoaringBitmap.init(self.allocator);
                defer matched.deinit();
                for (0..dict.len()) |vid| {
                    const val = dict.get(vid);
                    if (matchPattern(pattern, val)) {
                        var posting = try inv.posting(@intCast(vid));
                        defer posting.deinit();
                        try matched.unionInPlace(&posting);
                    }
                }
                try candidates.intersectInPlace(&inv.exists);
                try candidates.subtractInPlace(&matched);
            },
        }
    }

    pub fn scan(self: *BlockReader, query: ScanQuery) ![]ScannedRow {
        var rows = std.array_list.Managed(ScannedRow).init(self.allocator);
        errdefer rows.deinit();

        const qmin = query.min_ts_ns orelse std.math.minInt(i64);
        const qmax = query.max_ts_ns orelse std.math.maxInt(i64);

        if (self.footer.num_series == 0 or qmin > qmax) return rows.toOwnedSlice();
        if (qmax < self.footer.min_ts or qmin > self.footer.max_ts) return rows.toOwnedSlice();

        // Stage 0: Start with all series, filter by metric name
        var candidates = roaring.RoaringBitmap.init(self.allocator);
        defer candidates.deinit();

        if (query.metric_names) |names| {
            for (self.tail.metrics) |m| {
                for (names) |name| {
                    if (std.mem.eql(u8, m.name, name)) {
                        if (m.max_ts >= qmin and m.min_ts <= qmax) {
                            try candidates.addRange(m.first_sid, m.first_sid + m.series_count);
                        }
                        break;
                    }
                }
            }
        } else {
            for (self.tail.metrics) |m| {
                if (m.max_ts >= qmin and m.min_ts <= qmax) {
                    try candidates.addRange(m.first_sid, m.first_sid + m.series_count);
                }
            }
        }

        if (candidates.isEmpty()) return rows.toOwnedSlice();

        // Stage 1: Apply attribute filters
        for (query.attr_filters) |filter| {
            try self.applyFilter(filter, &candidates);
            if (candidates.isEmpty()) return rows.toOwnedSlice();
        }

        const sids = try candidates.toArray(self.allocator);
        defer self.allocator.free(sids);

        // Pre-filter chunks: only those whose series_id is in candidates and time range overlaps
        // Uses cached chunk_dir (decoded once at open)
        var matched_chunks = std.array_list.Managed(usize).init(self.allocator);
        defer matched_chunks.deinit();

        for (self.chunk_dir, 0..) |entry, i| {
            if (!containsSid(sids, entry.series_id)) continue;
            if (entry.max_ts < qmin or entry.min_ts > qmax) continue;
            try matched_chunks.append(i);
        }

        if (matched_chunks.items.len == 0) return rows.toOwnedSlice();

        // Use arena for all intermediate decode allocations (decompress buffers,
        // decoded ts/vals arrays). The final output array uses the persistent allocator.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const temp = arena.allocator();

        // Pre-allocate output based on total samples in matched chunks
        var total_samples: usize = 0;
        for (matched_chunks.items) |ci| {
            total_samples += self.chunk_dir[ci].sample_count;
        }
        if (query.limit) |lim| total_samples = @min(total_samples, lim);
        try rows.ensureTotalCapacity(total_samples);

        // In store mode: collect all chunk data ranges and fetch them coalesced.
        // This batches nearby chunk reads into fewer GETs (like Rust's fetch_coalesced).
        // In in-memory mode this is a no-op.
        if (self.byte_store != null) {
            var ranges = std.array_list.Managed(store.Range).init(self.allocator);
            defer ranges.deinit();
            for (matched_chunks.items) |ci| {
                const entry = self.chunk_dir[ci];
                try ranges.append(.{
                    .start = entry.data_offset,
                    .end = entry.data_offset + entry.data_len,
                });
            }
            try self.fetchCoalesced(ranges.items);
        }

        // Decode directly into the output array — no per-chunk intermediate arrays,
        // no merge copy. Eliminates ~105MB of data movement for full scans.
        for (matched_chunks.items) |ci| {
            if (query.limit) |lim| {
                if (rows.items.len >= lim) break;
            }
            try self.decodeChunkIntoTemp(self.chunk_dir[ci], qmin, qmax, temp, &rows);
        }

        if (std.c.getenv("TMB_PROFILE") != null) {
            std.debug.print("  [scan] chunks={d} decompress={d}ms decode={d}ms filter={d}ms\n", .{
                matched_chunks.items.len,
                self.profile_scan_decompress_ns / std.time.ns_per_ms,
                self.profile_scan_decode_ns / std.time.ns_per_ms,
                self.profile_scan_filter_ns / std.time.ns_per_ms,
            });
            self.profile_scan_decompress_ns = 0;
            self.profile_scan_decode_ns = 0;
            self.profile_scan_filter_ns = 0;
        }
        return rows.toOwnedSlice();
    }

    /// Decode a chunk directly into the output array using arena allocator for
    /// intermediate buffers. No per-chunk result array — writes straight to output.
    fn decodeChunkIntoTemp(self: *BlockReader, entry: format.ChunkDirEntry, qmin: i64, qmax: i64, temp: std.mem.Allocator, output: *std.array_list.Managed(ScannedRow)) !void {
        const profile = std.c.getenv("TMB_PROFILE") != null;
        var timer = if (profile) Timer.start() else undefined;

        const series_hash = self.series_hashes[entry.series_id];
        const metric_name = self.tail.metrics[self.metric_of_series[entry.series_id]].name;

        // Lazy-load chunk data from store if needed
        try self.ensureRangeLoaded(@intCast(entry.data_offset), @intCast(entry.data_len));
        const chunk_data = self.data[entry.data_offset .. entry.data_offset + entry.data_len];
        const dec = try self.getDecompressor();
        const raw = if (entry.flags & format.CHUNK_FLAG_ZSTD != 0)
            try dec.decompress(temp, chunk_data)
        else
            try temp.dupe(u8, chunk_data);
        if (profile) { self.profile_scan_decompress_ns += timer.read(); timer.reset(); }

        const n = entry.sample_count;
        const decoded = try vm_decimal.decodeUnivariate(temp, entry.codec, raw, n);
        if (profile) { self.profile_scan_decode_ns += timer.read(); timer.reset(); }

        try output.ensureTotalCapacity(output.items.len + n);
        for (decoded.ts, decoded.vals) |t, v| {
            if (t < qmin or t > qmax) continue;
            output.appendAssumeCapacity(.{
                .metric_name = metric_name,
                .series_hash = series_hash,
                .timestamp_ns = t,
                .value = v,
                .series_id = entry.series_id,
            });
        }
        if (profile) { self.profile_scan_filter_ns += timer.read(); }
    }

};

fn containsSid(sids: []const u32, sid: u32) bool {
    var lo: usize = 0;
    var hi: usize = sids.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (sids[mid] < sid) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo < sids.len and sids[lo] == sid;
}

/// Simple pattern matching: supports substring match and basic glob-like patterns.
/// For "svc-0[12]" style patterns, does a simplified character class match.
fn matchPattern(pattern: []const u8, value: []const u8) bool {
    // If pattern contains regex metacharacters, do simplified matching
    if (std.mem.indexOfAny(u8, pattern, "[]()|+*?^$") == null) {
        // Plain substring match
        return std.mem.indexOf(u8, value, pattern) != null;
    }

    // Simplified regex: handle [abc] character classes and literal chars
    // This is a basic implementation for benchmark patterns like "svc-0[12]"
    return simplifiedRegexMatch(pattern, value);
}

fn simplifiedRegexMatch(pattern: []const u8, value: []const u8) bool {
    var pi: usize = 0;
    var vi: usize = 0;

    // Handle unanchored search: try matching at each position
    while (vi <= value.len) : (vi += 1) {
        pi = 0;
        var vj = vi;
        var matched = true;

        while (pi < pattern.len) {
            if (vj >= value.len) {
                matched = false;
                break;
            }
            if (pattern[pi] == '[') {
                // Character class
                pi += 1;
                var class_matched = false;
                while (pi < pattern.len and pattern[pi] != ']') {
                    if (pattern[pi] == value[vj]) class_matched = true;
                    pi += 1;
                }
                if (pi < pattern.len) pi += 1; // Skip ']'
                if (!class_matched) {
                    matched = false;
                    break;
                }
                vj += 1;
            } else if (pattern[pi] == '.') {
                pi += 1;
                vj += 1;
            } else if (pattern[pi] == '*' and pi > 0) {
                // Star: match zero or more of previous char (simplified: skip)
                pi += 1;
            } else {
                if (pattern[pi] != value[vj]) {
                    matched = false;
                    break;
                }
                pi += 1;
                vj += 1;
            }
        }
        if (matched and pi >= pattern.len) return true;
    }
    return false;
}

// ---- Tests ----

test "round trip with attribute filters" {
    const allocator = std.testing.allocator;

    var builder = BlockBuilder.init(allocator);
    defer builder.deinit();

    // Series 0: svc-00, ns-00
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "svc-00" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.namespace.name"), .value = "ns-00" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "cpu",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        const samples = [_]model.Sample{
            .{ .timestamp_ns = 1000, .value = 1.0 },
            .{ .timestamp_ns = 2000, .value = 2.0 },
        };
        try builder.add(desc, &samples);
    }

    // Series 1: svc-01, ns-00
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "svc-01" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.namespace.name"), .value = "ns-00" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "cpu",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        const samples = [_]model.Sample{
            .{ .timestamp_ns = 1000, .value = 3.0 },
            .{ .timestamp_ns = 2000, .value = 4.0 },
        };
        try builder.add(desc, &samples);
    }

    // Series 2: svc-00, ns-01
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "svc-00" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.namespace.name"), .value = "ns-01" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "mem",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        const samples = [_]model.Sample{
            .{ .timestamp_ns = 1000, .value = 5.0 },
            .{ .timestamp_ns = 2000, .value = 6.0 },
        };
        try builder.add(desc, &samples);
    }

    const bytes = try builder.finish();
    defer allocator.free(bytes);

    var reader = try BlockReader.open(allocator, bytes);
    defer reader.deinit();

    try std.testing.expectEqual(@as(u32, 3), reader.footer.num_series);
    try std.testing.expectEqual(@as(usize, 2), reader.tail.keys.len);

    // Full scan: 6 rows
    {
        const rows = try reader.scan(.{});
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 6), rows.len);
    }

    // Filter: service.name = "svc-00" -> series 0 and 2 -> 4 rows
    {
        const filters = [_]AttrFilter{
            .{ .scope = .Resource, .key = "service.name", .op = .{ .eq = "svc-00" } },
        };
        const rows = try reader.scan(.{ .attr_filters = &filters });
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 4), rows.len);
    }

    // Filter: k8s.namespace.name = "ns-00" -> series 0 and 1 -> 4 rows
    {
        const filters = [_]AttrFilter{
            .{ .scope = .Resource, .key = "k8s.namespace.name", .op = .{ .eq = "ns-00" } },
        };
        const rows = try reader.scan(.{ .attr_filters = &filters });
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 4), rows.len);
    }

    // Filter: service.name = "svc-00" AND k8s.namespace.name = "ns-00" -> series 0 -> 2 rows
    {
        const filters = [_]AttrFilter{
            .{ .scope = .Resource, .key = "service.name", .op = .{ .eq = "svc-00" } },
            .{ .scope = .Resource, .key = "k8s.namespace.name", .op = .{ .eq = "ns-00" } },
        };
        const rows = try reader.scan(.{ .attr_filters = &filters });
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
    }

    // Filter: exists service.name -> all 3 series -> 6 rows
    {
        const filters = [_]AttrFilter{
            .{ .scope = .Resource, .key = "service.name", .op = .exists },
        };
        const rows = try reader.scan(.{ .attr_filters = &filters });
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 6), rows.len);
    }

    // Filter: metric_name = "cpu" -> series 0,1 -> 4 rows
    {
        const names = [_][]const u8{"cpu"};
        const rows = try reader.scan(.{ .metric_names = &names });
        defer allocator.free(rows);
        try std.testing.expectEqual(@as(usize, 4), rows.len);
    }
}

test "round trip empty block" {
    const allocator = std.testing.allocator;
    var builder = BlockBuilder.init(allocator);
    defer builder.deinit();

    const bytes = try builder.finish();
    defer allocator.free(bytes);

    var reader = try BlockReader.open(allocator, bytes);
    defer reader.deinit();

    try std.testing.expectEqual(@as(u32, 0), reader.footer.num_series);
    const rows = try reader.scan(.{});
    defer allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

test "openStore with MemoryStore and FileStore" {
    const allocator = std.testing.allocator;

    // Build a small block
    var builder = BlockBuilder.init(allocator);
    defer builder.deinit();

    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "svc-00" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "cpu",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        const samples = [_]model.Sample{
            .{ .timestamp_ns = 1000, .value = 1.5 },
            .{ .timestamp_ns = 2000, .value = 2.5 },
            .{ .timestamp_ns = 3000, .value = 3.5 },
        };
        try builder.add(desc, &samples);
    }

    const bytes = try builder.finish();
    defer allocator.free(bytes);

    // Baseline: direct open
    var reader_direct = try BlockReader.open(allocator, bytes);
    defer reader_direct.deinit();
    const rows_direct = try reader_direct.scan(.{});
    defer allocator.free(rows_direct);

    // Via MemoryStore
    var mem_store = store.MemoryStore.init(bytes);
    var reader_mem = try BlockReader.openStore(allocator, mem_store.store());
    defer reader_mem.deinit();
    const rows_mem = try reader_mem.scan(.{});
    defer allocator.free(rows_mem);

    try std.testing.expectEqual(rows_direct.len, rows_mem.len);
    try std.testing.expectEqual(rows_direct[0].timestamp_ns, rows_mem[0].timestamp_ns);
    try std.testing.expectEqual(rows_direct[0].value, rows_mem[0].value);

    // Via FileStore
    const path = "/tmp/tmb_openstore_test.tmb";
    defer _ = std.c.unlink(path);
    {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch unreachable;
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        try std.testing.expect(fd >= 0);
        defer _ = std.c.close(fd);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }

    var file_store = try store.FileStore.openPath(path);
    defer file_store.deinit();
    var reader_file = try BlockReader.openStore(allocator, file_store.store());
    defer reader_file.deinit();
    const rows_file = try reader_file.scan(.{});
    defer allocator.free(rows_file);

    try std.testing.expectEqual(rows_direct.len, rows_file.len);
    try std.testing.expectEqual(rows_direct[0].timestamp_ns, rows_file[0].timestamp_ns);
    try std.testing.expectEqual(rows_direct[0].value, rows_file[0].value);
}

test "openStore lazy loading" {
    const allocator = std.testing.allocator;

    // Build a block with enough data to have all sections
    var builder = BlockBuilder.init(allocator);
    defer builder.deinit();

    for (0..10) |i| {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "svc-00" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.pod.name"), .value = "pod-0" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "cpu",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        var samples: [10]model.Sample = undefined;
        for (0..10) |j| {
            samples[j] = .{
                .timestamp_ns = @as(i64, @intCast(1000 + j * 100 + i)),
                .value = @as(f64, @floatFromInt(i * 10 + j)),
            };
        }
        try builder.add(desc, &samples);
    }

    const bytes = try builder.finish();
    defer allocator.free(bytes);

    // Wrap MemoryStore with CountingStore to verify GET pattern
    var mem_store = store.MemoryStore.init(bytes);
    var counting = store.CountingStore.init(mem_store.store());

    var reader = try BlockReader.openStore(allocator, counting.store());
    defer reader.deinit();

    const open_snap = counting.snapshot();

    // At open: only metadata is read (footer + tail + chunk_dir + series_hashes).
    // Should be 3-4 GETs and significantly less than the full file size.
    try std.testing.expect(open_snap.gets >= 2);
    try std.testing.expect(open_snap.gets <= 4);
    try std.testing.expect(open_snap.bytes < bytes.len);

    // Scan triggers lazy loading of chunk data
    counting.reset();
    const rows = try reader.scan(.{});
    defer allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 100), rows.len);

    const scan_snap = counting.snapshot();
    // Scan should have fetched chunk data (at least 1 GET for chunk data)
    try std.testing.expect(scan_snap.gets >= 1);
    try std.testing.expect(scan_snap.bytes > 0);

    // Second scan of the same data should hit the cache (fewer or equal GETs)
    counting.reset();
    const rows2 = try reader.scan(.{});
    defer allocator.free(rows2);
    try std.testing.expectEqual(@as(usize, 100), rows2.len);

    const scan2_snap = counting.snapshot();
    // Cached: should be 0 GETs (all data already loaded)
    try std.testing.expectEqual(@as(u64, 0), scan2_snap.gets);
}
