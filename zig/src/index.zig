const std = @import("std");
const roaring = @import("roaring.zig");
const codec = @import("codec.zig");

// ---- Dictionary encoding with common prefix compression ----

/// Encoded dictionary using front-coding (prefix sharing with previous value).
/// Format: [cardinality: u32][prefix_lens: varint × N][suffix_lens: varint × N][suffixes]
/// Values must be sorted. Each value shares a prefix with the previous value,
/// which is far more effective than a single global prefix for sorted data.
pub fn encodeDict(allocator: std.mem.Allocator, values: []const []const u8) ![]u8 {
    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();

    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, @intCast(values.len), .little);
    try buf.appendSlice(&tmp);

    if (values.len == 0) return buf.toOwnedSlice();

    // Compute prefix lengths (shared with previous value) and suffix lengths
    const n = values.len;
    const prefix_lens = try allocator.alloc(u32, n);
    defer allocator.free(prefix_lens);
    const suffix_lens = try allocator.alloc(u32, n);
    defer allocator.free(suffix_lens);

    prefix_lens[0] = 0;
    suffix_lens[0] = @intCast(values[0].len);
    for (1..n) |i| {
        const prev = values[i - 1];
        const curr = values[i];
        var pl: usize = 0;
        const max_pl = @min(prev.len, curr.len);
        while (pl < max_pl and prev[pl] == curr[pl]) : (pl += 1) {}
        prefix_lens[i] = @intCast(pl);
        suffix_lens[i] = @intCast(curr.len - pl);
    }

    // Write prefix lengths as varints
    for (prefix_lens) |pl| try codec.putVarint(&buf, pl);
    // Write suffix lengths as varints
    for (suffix_lens) |sl| try codec.putVarint(&buf, sl);
    // Write suffixes
    for (values, 0..) |v, i| {
        try buf.appendSlice(v[prefix_lens[i]..]);
    }

    return buf.toOwnedSlice();
}

/// Decoded dictionary: provides lookup and iteration over sorted values.
pub const Dictionary = struct {
    allocator: std.mem.Allocator,
    values: [][]u8,
    arena: std.heap.ArenaAllocator,

    pub fn decode(backing_allocator: std.mem.Allocator, data: []const u8) !Dictionary {
        var arena = std.heap.ArenaAllocator.init(backing_allocator);
        errdefer arena.deinit();
        const allocator = arena.allocator();

        if (data.len < 4) return error.InvalidDictionary;
        const n = std.mem.readInt(u32, data[0..4], .little);
        if (n == 0) {
            return .{
                .allocator = backing_allocator,
                .values = try allocator.alloc([]u8, 0),
                .arena = arena,
            };
        }

        var pos: usize = 4;

        // Read prefix lengths (shared with previous value)
        var prefix_lens = try allocator.alloc(usize, n);
        for (0..n) |i| {
            prefix_lens[i] = try codec.getVarint(data, &pos);
        }

        // Read suffix lengths
        var suffix_lens = try allocator.alloc(usize, n);
        for (0..n) |i| {
            suffix_lens[i] = try codec.getVarint(data, &pos);
        }

        // Read suffixes and reconstruct values using front-coding
        var values = try allocator.alloc([]u8, n);
        for (0..n) |i| {
            if (pos + suffix_lens[i] > data.len) return error.InvalidDictionary;
            const total_len = prefix_lens[i] + suffix_lens[i];
            const val = try allocator.alloc(u8, total_len);
            if (i == 0) {
                // First value: no prefix to copy
                @memcpy(val[0..suffix_lens[i]], data[pos .. pos + suffix_lens[i]]);
            } else {
                // Copy shared prefix from previous value, then append suffix
                @memcpy(val[0..prefix_lens[i]], values[i - 1][0..prefix_lens[i]]);
                @memcpy(val[prefix_lens[i]..], data[pos .. pos + suffix_lens[i]]);
            }
            values[i] = val;
            pos += suffix_lens[i];
        }

        return .{
            .allocator = backing_allocator,
            .values = values,
            .arena = arena,
        };
    }

    pub fn deinit(self: *Dictionary) void {
        self.arena.deinit();
    }

    pub fn len(self: *const Dictionary) usize {
        return self.values.len;
    }

    pub fn get(self: *const Dictionary, i: usize) []const u8 {
        return self.values[i];
    }

    /// Binary search for a value, returns its index or null.
    pub fn lookup(self: *const Dictionary, value: []const u8) ?u32 {
        var lo: usize = 0;
        var hi: usize = self.values.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, self.values[mid], value)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return @intCast(mid),
            }
        }
        return null;
    }
};

// ---- Postings lists (inverted index) ----

/// A posting entry in the directory: either a singleton or a reference to a Roaring bitmap.
pub const PostingTag = enum(u8) {
    singleton = 0,
    roaring = 1,
};

/// Build the inverted index payload: [cardinality: u32][exists_bitmap][posting_dir][postings_payload]
/// posting_dir entries are 9 bytes: [tag: u8][a: u32][b: u32]
///   - singleton: a = the series_id, b = 0
///   - roaring: a = offset into payload, b = length
pub fn buildInvertedIndex(
    allocator: std.mem.Allocator,
    entries: []const Entry,
    sorted_values: []const []const u8,
) !struct { inv: []u8, dict: []u8, fwd: []u8 } {
    // Build value -> id map
    var value_to_id = std.StringHashMap(u32).init(allocator);
    defer value_to_id.deinit();
    for (sorted_values, 0..) |v, i| {
        try value_to_id.put(v, @intCast(i));
    }

    // Collect series IDs per value_id using ArrayLists (bulk construction)
    var postings_lists = try allocator.alloc(std.array_list.Managed(u32), sorted_values.len);
    defer {
        for (postings_lists) |*list| list.deinit();
        allocator.free(postings_lists);
    }
    for (0..sorted_values.len) |i| {
        postings_lists[i] = std.array_list.Managed(u32).init(allocator);
    }

    // Collect all series IDs for exists bitmap
    var exists_list = std.array_list.Managed(u32).init(allocator);
    defer exists_list.deinit();

    for (entries) |e| {
        try exists_list.append(e.series_id);
        const vid = value_to_id.get(e.value) orelse return error.ValueNotInDictionary;
        try postings_lists[vid].append(e.series_id);
    }

    // Build exists bitmap in bulk (entries are already sorted by series_id)
    var exists = try roaring.RoaringBitmap.fromSortedArray(allocator, exists_list.items);
    defer exists.deinit();

    // Serialize exists bitmap
    const exists_bytes = try exists.serialize(allocator);
    defer allocator.free(exists_bytes);

    // Build posting directory and payload using bulk construction
    var dir = std.array_list.Managed(u8).init(allocator);
    defer dir.deinit();
    var payload = std.array_list.Managed(u8).init(allocator);
    defer payload.deinit();

    // Check if all postings are singletons (each value maps to exactly 1 series).
    // If so, use a compact format: [0xFF][series_ids: u32 × cardinality]
    // instead of 9-byte directory entries. Saves 5 bytes per entry.
    var all_singletons = true;
    for (postings_lists) |*list| {
        if (list.items.len != 1) {
            all_singletons = false;
            break;
        }
    }

    if (all_singletons and sorted_values.len > 0) {
        // Compact all-singletons format
        try dir.append(0xFF);
        var tmp: [4]u8 = undefined;
        for (postings_lists) |*list| {
            std.mem.writeInt(u32, &tmp, list.items[0], .little);
            try dir.appendSlice(&tmp);
        }
    } else {
        for (postings_lists) |*list| {
            const card = list.items.len;
            if (card == 0) {
                // Empty posting - use singleton tag with 0 (shouldn't happen with valid data)
                try dir.append(@intFromEnum(PostingTag.singleton));
                var tmp: [4]u8 = undefined;
                std.mem.writeInt(u32, &tmp, 0, .little);
                try dir.appendSlice(&tmp);
                std.mem.writeInt(u32, &tmp, 0, .little);
                try dir.appendSlice(&tmp);
            } else if (card == 1) {
                try dir.append(@intFromEnum(PostingTag.singleton));
                var tmp: [4]u8 = undefined;
                std.mem.writeInt(u32, &tmp, list.items[0], .little);
                try dir.appendSlice(&tmp);
                std.mem.writeInt(u32, &tmp, 0, .little);
                try dir.appendSlice(&tmp);
            } else {
                // Bulk-build the Roaring bitmap from sorted array
                var bm = try roaring.RoaringBitmap.fromSortedArray(allocator, list.items);
                defer bm.deinit();
                const serialized = try bm.serialize(allocator);
                defer allocator.free(serialized);
                try dir.append(@intFromEnum(PostingTag.roaring));
                var tmp: [4]u8 = undefined;
                std.mem.writeInt(u32, &tmp, @intCast(payload.items.len), .little);
                try dir.appendSlice(&tmp);
                std.mem.writeInt(u32, &tmp, @intCast(serialized.len), .little);
                try dir.appendSlice(&tmp);
                try payload.appendSlice(serialized);
            }
        }
    }

    // Assemble inv: [cardinality][exists_len][exists][dir][payload]
    var inv = std.array_list.Managed(u8).init(allocator);
    errdefer inv.deinit();
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, @intCast(sorted_values.len), .little);
    try inv.appendSlice(&tmp);
    std.mem.writeInt(u32, &tmp, @intCast(exists_bytes.len), .little);
    try inv.appendSlice(&tmp);
    try inv.appendSlice(exists_bytes);
    try inv.appendSlice(dir.items);
    try inv.appendSlice(payload.items);

    // Build dictionary
    const dict = try encodeDict(allocator, sorted_values);

    // Build forward index: [count][sids_len][delta_varints][vids_len][varints]
    var fwd = std.array_list.Managed(u8).init(allocator);
    errdefer fwd.deinit();

    var sids_buf = std.array_list.Managed(u8).init(allocator);
    defer sids_buf.deinit();
    var vids_buf = std.array_list.Managed(u8).init(allocator);
    defer vids_buf.deinit();

    var prev_sid: u32 = 0;
    for (entries, 0..) |e, i| {
        const delta = if (i == 0) e.series_id else e.series_id - prev_sid;
        try codec.putVarint(&sids_buf, delta);
        prev_sid = e.series_id;
        const vid = value_to_id.get(e.value) orelse return error.ValueNotInDictionary;
        try codec.putVarint(&vids_buf, vid);
    }

    std.mem.writeInt(u32, &tmp, @intCast(entries.len), .little);
    try fwd.appendSlice(&tmp);
    std.mem.writeInt(u32, &tmp, @intCast(sids_buf.items.len), .little);
    try fwd.appendSlice(&tmp);
    try fwd.appendSlice(sids_buf.items);
    std.mem.writeInt(u32, &tmp, @intCast(vids_buf.items.len), .little);
    try fwd.appendSlice(&tmp);
    try fwd.appendSlice(vids_buf.items);

    return .{
        .inv = try inv.toOwnedSlice(),
        .dict = dict,
        .fwd = try fwd.toOwnedSlice(),
    };
}

pub const Entry = struct {
    series_id: u32,
    value: []const u8,
};

/// Decoded inverted index for querying.
pub const InvertedIndex = struct {
    allocator: std.mem.Allocator,
    cardinality: u32,
    exists: roaring.RoaringBitmap,
    dir: []const u8,
    dir_format: u8, // 0 = standard 9-byte entries, 1 = all-singletons compact
    payload: []const u8,
    owned_data: []u8,

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !InvertedIndex {
        const owned = try allocator.dupe(u8, data);
        errdefer allocator.free(owned);

        var pos: usize = 0;
        if (data.len < 8) return error.InvalidInvertedIndex;
        const cardinality = std.mem.readInt(u32, data[0..4], .little);
        const exists_len = std.mem.readInt(u32, data[4..8], .little);
        pos = 8;

        if (pos + exists_len > data.len) return error.InvalidInvertedIndex;
        var exists = try roaring.RoaringBitmap.deserialize(allocator, data[pos .. pos + exists_len]);
        errdefer exists.deinit();
        pos += exists_len;

        // Detect directory format: 0xFF means all-singletons compact format
        var dir_format: u8 = 0;
        var dir_len: usize = 0;
        if (pos < data.len and data[pos] == 0xFF) {
            dir_format = 1;
            dir_len = 1 + @as(usize, cardinality) * 4; // flag + u32 per entry
        } else {
            dir_format = 0;
            dir_len = @as(usize, cardinality) * 9;
        }

        if (pos + dir_len > data.len) return error.InvalidInvertedIndex;
        const dir = owned[pos .. pos + dir_len];
        pos += dir_len;

        const payload = owned[pos..];

        return .{
            .allocator = allocator,
            .cardinality = cardinality,
            .exists = exists,
            .dir = dir,
            .dir_format = dir_format,
            .payload = payload,
            .owned_data = owned,
        };
    }

    pub fn deinit(self: *InvertedIndex) void {
        self.exists.deinit();
        self.allocator.free(self.owned_data);
    }

    /// Get the posting (bitmap of series_ids) for a value id.
    pub fn posting(self: *const InvertedIndex, vid: u32) !roaring.RoaringBitmap {
        if (vid >= self.cardinality) return error.PostingOutOfRange;

        if (self.dir_format == 1) {
            // All-singletons compact format: [0xFF][series_id: u32 × cardinality]
            const offset = 1 + @as(usize, vid) * 4;
            const sid = std.mem.readInt(u32, self.dir[offset..][0..4], .little);
            var bm = roaring.RoaringBitmap.init(self.allocator);
            errdefer bm.deinit();
            try bm.add(sid);
            return bm;
        }

        const offset = @as(usize, vid) * 9;
        const tag = self.dir[offset];
        const a = std.mem.readInt(u32, self.dir[offset + 1 ..][0..4], .little);
        const b = std.mem.readInt(u32, self.dir[offset + 5 ..][0..4], .little);

        switch (tag) {
            @intFromEnum(PostingTag.singleton) => {
                var bm = roaring.RoaringBitmap.init(self.allocator);
                errdefer bm.deinit();
                try bm.add(a);
                return bm;
            },
            @intFromEnum(PostingTag.roaring) => {
                if (a + b > self.payload.len) return error.PostingOutOfRange;
                return roaring.RoaringBitmap.deserialize(self.allocator, self.payload[a .. a + b]);
            },
            else => return error.BadPostingTag,
        }
    }
};

/// Decoded forward index: series_id -> value_id mapping.
pub const ForwardIndex = struct {
    allocator: std.mem.Allocator,
    sids: []u32,
    vids: []u32,

    pub fn decode(allocator: std.mem.Allocator, data: []const u8) !ForwardIndex {
        var pos: usize = 0;
        if (data.len < 8) return error.InvalidForwardIndex;
        const n = std.mem.readInt(u32, data[0..4], .little);
        const sids_len = std.mem.readInt(u32, data[4..8], .little);
        pos = 8;

        if (pos + sids_len > data.len) return error.InvalidForwardIndex;
        const sids_data = data[pos .. pos + sids_len];
        pos += sids_len;

        if (pos + 4 > data.len) return error.InvalidForwardIndex;
        const vids_len = std.mem.readInt(u32, data[pos..][0..4], .little);
        pos += 4;
        if (pos + vids_len > data.len) return error.InvalidForwardIndex;
        const vids_data = data[pos .. pos + vids_len];

        var sids = try allocator.alloc(u32, n);
        errdefer allocator.free(sids);
        var vids = try allocator.alloc(u32, n);
        errdefer allocator.free(vids);

        var sp: usize = 0;
        var vp: usize = 0;
        var sid: u32 = 0;
        for (0..n) |i| {
            const delta = try codec.getVarint(sids_data, &sp);
            sid += delta;
            sids[i] = sid;
            vids[i] = try codec.getVarint(vids_data, &vp);
        }

        return .{ .allocator = allocator, .sids = sids, .vids = vids };
    }

    pub fn deinit(self: *ForwardIndex) void {
        self.allocator.free(self.sids);
        self.allocator.free(self.vids);
    }

    /// Look up value ids for a set of sorted series ids. Returns null for series lacking the key.
    pub fn lookup(self: *const ForwardIndex, allocator: std.mem.Allocator, sorted_sids: []const u32) ![]?u32 {
        var result = try allocator.alloc(?u32, sorted_sids.len);
        @memset(result, null);

        var j: usize = 0;
        for (sorted_sids, 0..) |sid, i| {
            while (j < self.sids.len and self.sids[j] < sid) j += 1;
            if (j < self.sids.len and self.sids[j] == sid) {
                result[i] = self.vids[j];
            }
        }
        return result;
    }
};

// ---- Tests ----

test "dictionary round trip" {
    const allocator = std.testing.allocator;
    const values = [_][]const u8{ "svc-00", "svc-01", "svc-02", "svc-10", "svc-11" };
    const encoded = try encodeDict(allocator, &values);
    defer allocator.free(encoded);

    var dict = try Dictionary.decode(allocator, encoded);
    defer dict.deinit();

    try std.testing.expectEqual(@as(usize, 5), dict.len());
    try std.testing.expectEqualStrings("svc-00", dict.get(0));
    try std.testing.expectEqualStrings("svc-11", dict.get(4));
    try std.testing.expectEqual(@as(?u32, 2), dict.lookup("svc-02"));
    try std.testing.expectEqual(@as(?u32, null), dict.lookup("svc-99"));
}

test "dictionary with common prefix" {
    const allocator = std.testing.allocator;
    var values: [100][]const u8 = undefined;
    var buf: [100][32]u8 = undefined;
    for (0..100) |i| {
        const s = std.fmt.bufPrint(&buf[i], "svc-07-pod-{d:0>4}", .{i}) catch unreachable;
        values[i] = s;
    }
    // Sort (they should already be sorted)
    const encoded = try encodeDict(allocator, &values);
    defer allocator.free(encoded);

    // With common prefix "svc-07-pod-", encoding should be much smaller than raw
    var raw_size: usize = 0;
    for (values) |v| raw_size += v.len;
    try std.testing.expect(encoded.len < raw_size);

    var dict = try Dictionary.decode(allocator, encoded);
    defer dict.deinit();
    try std.testing.expectEqual(@as(usize, 100), dict.len());
    try std.testing.expectEqualStrings("svc-07-pod-0000", dict.get(0));
    try std.testing.expectEqualStrings("svc-07-pod-0099", dict.get(99));
}

test "inverted index round trip" {
    const allocator = std.testing.allocator;
    const entries = [_]Entry{
        .{ .series_id = 0, .value = "b" },
        .{ .series_id = 3, .value = "a" },
        .{ .series_id = 4, .value = "b" },
        .{ .series_id = 9, .value = "c" },
        .{ .series_id = 100, .value = "b" },
    };
    const sorted_values = [_][]const u8{ "a", "b", "c" };

    const result = try buildInvertedIndex(allocator, &entries, &sorted_values);
    defer allocator.free(result.inv);
    defer allocator.free(result.dict);
    defer allocator.free(result.fwd);

    // Decode and verify inverted index
    var inv = try InvertedIndex.decode(allocator, result.inv);
    defer inv.deinit();

    try std.testing.expectEqual(@as(u32, 3), inv.cardinality);
    try std.testing.expect(inv.exists.contains(0));
    try std.testing.expect(inv.exists.contains(100));
    try std.testing.expect(!inv.exists.contains(1));

    // Posting for "a" (vid=0) should be {3}
    var p_a = try inv.posting(0);
    defer p_a.deinit();
    try std.testing.expectEqual(@as(u64, 1), p_a.cardinality());
    try std.testing.expect(p_a.contains(3));

    // Posting for "b" (vid=1) should be {0, 4, 100}
    var p_b = try inv.posting(1);
    defer p_b.deinit();
    try std.testing.expectEqual(@as(u64, 3), p_b.cardinality());
    try std.testing.expect(p_b.contains(0));
    try std.testing.expect(p_b.contains(4));
    try std.testing.expect(p_b.contains(100));

    // Decode and verify forward index
    var fwd = try ForwardIndex.decode(allocator, result.fwd);
    defer fwd.deinit();

    try std.testing.expectEqual(@as(usize, 5), fwd.sids.len);
    try std.testing.expectEqual(@as(u32, 0), fwd.sids[0]);
    try std.testing.expectEqual(@as(u32, 100), fwd.sids[4]);

    // Lookup
    const lookup_sids = [_]u32{ 0, 3, 4, 9, 100, 200 };
    const looked_up = try fwd.lookup(allocator, &lookup_sids);
    defer allocator.free(looked_up);
    try std.testing.expectEqual(@as(?u32, 1), looked_up[0]); // "b"
    try std.testing.expectEqual(@as(?u32, 0), looked_up[1]); // "a"
    try std.testing.expectEqual(@as(?u32, 1), looked_up[2]); // "b"
    try std.testing.expectEqual(@as(?u32, 2), looked_up[3]); // "c"
    try std.testing.expectEqual(@as(?u32, 1), looked_up[4]); // "b"
    try std.testing.expectEqual(@as(?u32, null), looked_up[5]); // missing
}
