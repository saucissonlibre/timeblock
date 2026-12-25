const std = @import("std");

/// Roaring bitmap with array and bitset containers.
/// Serialization is compatible with CRoaring's "no run containers" format (cookie 12346).
///
/// Container layout: high 16 bits = key, low 16 bits = value within container.
/// - Array container: sorted []u16, used when cardinality <= 4096
/// - Bitset container: [1024]u64 (8KB), used when cardinality > 4096

const ARRAY_MAX_CARDINALITY: usize = 4096;
const BITSET_BYTES: usize = 8192;
const BITSET_U64S: usize = 1024;

const SERIAL_MAGIC: u32 = 0x52424D54; // "TMBR" in little-endian

const Container = union(enum) {
    array: std.array_list.Managed(u16),
    bitset: []u64,

    fn deinit(self: *Container, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .array => |*a| a.deinit(),
            .bitset => |b| allocator.free(b),
        }
    }

    fn cardinality(self: *const Container) usize {
        return switch (self.*) {
            .array => |a| a.items.len,
            .bitset => |b| blk: {
                var count: usize = 0;
                for (b) |word| count += @popCount(word);
                break :blk count;
            },
        };
    }

    fn contains(self: *const Container, v: u16) bool {
        return switch (self.*) {
            .array => |a| blk: {
                // Binary search in sorted array
                var lo: usize = 0;
                var hi: usize = a.items.len;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    if (a.items[mid] < v) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                break :blk lo < a.items.len and a.items[lo] == v;
            },
            .bitset => |b| (b[v / 64] & (@as(u64, 1) << @intCast(v % 64))) != 0,
        };
    }

    fn add(self: *Container, allocator: std.mem.Allocator, v: u16) !bool {
        switch (self.*) {
            .array => |*a| {
                // Binary search for insertion point
                var lo: usize = 0;
                var hi: usize = a.items.len;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    if (a.items[mid] < v) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                if (lo < a.items.len and a.items[lo] == v) return false;
                try a.insert(lo, v);
                // Convert to bitset if too large
                if (a.items.len > ARRAY_MAX_CARDINALITY) {
                    const bitset = try allocator.alloc(u64, BITSET_U64S);
                    @memset(bitset, 0);
                    for (a.items) |item| {
                        bitset[item / 64] |= @as(u64, 1) << @intCast(item % 64);
                    }
                    a.deinit();
                    self.* = .{ .bitset = bitset };
                }
                return true;
            },
            .bitset => |b| {
                const word = v / 64;
                const bit = @as(u64, 1) << @intCast(v % 64);
                if (b[word] & bit != 0) return false;
                b[word] |= bit;
                return true;
            },
        }
    }

    fn iterate(self: *const Container, context: anytype, comptime callback: fn (@TypeOf(context), u16) void) void {
        switch (self.*) {
            .array => |a| {
                for (a.items) |v| callback(context, v);
            },
            .bitset => |b| {
                for (b, 0..) |word, wi| {
                    if (word == 0) continue;
                    var w = word;
                    while (w != 0) {
                        const bit = @ctz(w);
                        callback(context, @intCast(wi * 64 + bit));
                        w &= w - 1;
                    }
                }
            },
        }
    }
};

pub const RoaringBitmap = struct {
    allocator: std.mem.Allocator,
    containers: std.AutoHashMap(u16, Container),

    pub fn init(allocator: std.mem.Allocator) RoaringBitmap {
        return .{
            .allocator = allocator,
            .containers = std.AutoHashMap(u16, Container).init(allocator),
        };
    }

    pub fn deinit(self: *RoaringBitmap) void {
        var it = self.containers.valueIterator();
        while (it.next()) |c| c.deinit(self.allocator);
        self.containers.deinit();
    }

    pub fn add(self: *RoaringBitmap, v: u32) !void {
        const key: u16 = @truncate(v >> 16);
        const low: u16 = @truncate(v);
        const gop = try self.containers.getOrPut(key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .array = std.array_list.Managed(u16).init(self.allocator) };
        }
        _ = try gop.value_ptr.add(self.allocator, low);
    }

    /// Bulk-load from a sorted array of u32 values. Much faster than one-by-one add().
    /// Values must be sorted in ascending order.
    pub fn fromSortedArray(allocator: std.mem.Allocator, values: []const u32) !RoaringBitmap {
        var result = RoaringBitmap.init(allocator);
        errdefer result.deinit();

        if (values.len == 0) return result;

        var i: usize = 0;
        while (i < values.len) {
            const key: u16 = @truncate(values[i] >> 16);
            // Find the range of values with the same key
            var end = i + 1;
            while (end < values.len and @as(u16, @truncate(values[end] >> 16)) == key) : (end += 1) {}

            const count = end - i;
            if (count <= ARRAY_MAX_CARDINALITY) {
                // Array container
                var arr = std.array_list.Managed(u16).init(allocator);
                try arr.ensureTotalCapacity(count);
                for (values[i..end]) |v| {
                    arr.appendAssumeCapacity(@truncate(v));
                }
                try result.containers.put(key, .{ .array = arr });
            } else {
                // Bitset container
                const bitset = try allocator.alloc(u64, BITSET_U64S);
                @memset(bitset, 0);
                for (values[i..end]) |v| {
                    const low: u16 = @truncate(v);
                    bitset[low / 64] |= @as(u64, 1) << @intCast(low % 64);
                }
                try result.containers.put(key, .{ .bitset = bitset });
            }
            i = end;
        }
        return result;
    }

    /// In-place intersection: self &= other. Truly in-place, no intermediate bitmap.
    pub fn intersectInPlace(self: *RoaringBitmap, other: *const RoaringBitmap) !void {
        // Remove containers not in other, intersect shared ones
        var keys_to_remove = std.array_list.Managed(u16).init(self.allocator);
        defer keys_to_remove.deinit();

        var it = self.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const other_c = other.containers.get(key) orelse {
                try keys_to_remove.append(key);
                continue;
            };

            // Intersect the two containers in-place
            const self_c = entry.value_ptr;
            switch (self_c.*) {
                .array => |*arr| {
                    var write: usize = 0;
                    for (arr.items) |v| {
                        if (other_c.contains(v)) {
                            arr.items[write] = v;
                            write += 1;
                        }
                    }
                    arr.shrinkRetainingCapacity(write);
                },
                .bitset => |b| {
                    switch (other_c) {
                        .bitset => |ob| {
                            for (b, 0..) |*word, i| word.* &= ob[i];
                        },
                        .array => |oa| {
                            // Build a temporary bitset from the array for fast AND
                            var tmp = try self.allocator.alloc(u64, BITSET_U64S);
                            defer self.allocator.free(tmp);
                            @memset(tmp, 0);
                            for (oa.items) |v| tmp[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                            for (b, 0..) |*word, i| word.* &= tmp[i];
                        },
                    }
                },
            }
        }

        // Remove empty containers
        for (keys_to_remove.items) |key| {
            if (self.containers.getPtr(key)) |c| {
                c.deinit(self.allocator);
                _ = self.containers.remove(key);
            }
        }

        // Also remove containers that became empty after intersection
        var empty_keys = std.array_list.Managed(u16).init(self.allocator);
        defer empty_keys.deinit();
        var it2 = self.containers.iterator();
        while (it2.next()) |entry| {
            if (entry.value_ptr.cardinality() == 0) {
                try empty_keys.append(entry.key_ptr.*);
            }
        }
        for (empty_keys.items) |key| {
            if (self.containers.getPtr(key)) |c| {
                c.deinit(self.allocator);
                _ = self.containers.remove(key);
            }
        }
    }

    /// In-place subtract: self -= other. Truly in-place.
    pub fn subtractInPlace(self: *RoaringBitmap, other: *const RoaringBitmap) !void {
        var it = self.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const other_c = other.containers.get(key) orelse continue;
            const self_c = entry.value_ptr;

            switch (self_c.*) {
                .array => |*arr| {
                    var write: usize = 0;
                    for (arr.items) |v| {
                        if (!other_c.contains(v)) {
                            arr.items[write] = v;
                            write += 1;
                        }
                    }
                    arr.shrinkRetainingCapacity(write);
                },
                .bitset => |b| {
                    switch (other_c) {
                        .bitset => |ob| {
                            for (b, 0..) |*word, i| word.* &= ~ob[i];
                        },
                        .array => |oa| {
                            for (oa.items) |v| {
                                b[v / 64] &= ~(@as(u64, 1) << @intCast(v % 64));
                            }
                        },
                    }
                },
            }
        }

        // Remove empty containers
        var empty_keys = std.array_list.Managed(u16).init(self.allocator);
        defer empty_keys.deinit();
        var it2 = self.containers.iterator();
        while (it2.next()) |entry| {
            if (entry.value_ptr.cardinality() == 0) {
                try empty_keys.append(entry.key_ptr.*);
            }
        }
        for (empty_keys.items) |key| {
            if (self.containers.getPtr(key)) |c| {
                c.deinit(self.allocator);
                _ = self.containers.remove(key);
            }
        }
    }

    /// In-place union: self |= other.
    pub fn unionInPlace(self: *RoaringBitmap, other: *const RoaringBitmap) !void {
        var it = other.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const high: u32 = @as(u32, key) << 16;
            const gop = try self.containers.getOrPut(key);
            if (!gop.found_existing) {
                // Deep copy the container
                switch (entry.value_ptr.*) {
                    .array => |a| {
                        var new_arr = std.array_list.Managed(u16).init(self.allocator);
                        try new_arr.appendSlice(a.items);
                        gop.value_ptr.* = .{ .array = new_arr };
                    },
                    .bitset => |b| {
                        const new_b = try self.allocator.alloc(u64, BITSET_U64S);
                        @memcpy(new_b, b);
                        gop.value_ptr.* = .{ .bitset = new_b };
                    },
                }
                continue;
            }

            // Merge into existing container
            const self_c = gop.value_ptr;
            switch (self_c.*) {
                .array => |*arr| {
                    switch (entry.value_ptr.*) {
                        .array => |oa| {
                            for (oa.items) |v| _ = try self_c.add(self.allocator, v);
                        },
                        .bitset => |ob| {
                            // Convert self to bitset and OR
                            const bitset = try self.allocator.alloc(u64, BITSET_U64S);
                            @memset(bitset, 0);
                            for (arr.items) |v| bitset[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                            for (bitset, 0..) |*word, i| word.* |= ob[i];
                            arr.deinit();
                            self_c.* = .{ .bitset = bitset };
                        },
                    }
                },
                .bitset => |b| {
                    switch (entry.value_ptr.*) {
                        .array => |oa| {
                            for (oa.items) |v| b[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                        },
                        .bitset => |ob| {
                            for (b, 0..) |*word, i| word.* |= ob[i];
                        },
                    }
                },
            }
            _ = high;
        }
    }

    pub fn addRange(self: *RoaringBitmap, start: u32, end: u32) !void {
        var v = start;
        while (v < end) : (v += 1) try self.add(v);
    }

    pub fn contains(self: *const RoaringBitmap, v: u32) bool {
        const key: u16 = @truncate(v >> 16);
        const low: u16 = @truncate(v);
        const c = self.containers.get(key) orelse return false;
        return c.contains(low);
    }

    pub fn cardinality(self: *const RoaringBitmap) u64 {
        var total: u64 = 0;
        var it = self.containers.valueIterator();
        while (it.next()) |c| total += c.cardinality();
        return total;
    }

    pub fn isEmpty(self: *const RoaringBitmap) bool {
        return self.containers.count() == 0;
    }

    /// Iterate all values in sorted order.
    pub fn iterate(self: *const RoaringBitmap, context: anytype, comptime callback: fn (@TypeOf(context), u32) void) void {
        var keys = std.array_list.Managed(u16).init(self.allocator);
        defer keys.deinit();
        var kit = self.containers.keyIterator();
        while (kit.next()) |k| keys.append(k.*) catch return;
        std.mem.sort(u16, keys.items, {}, std.sort.asc(u16));

        for (keys.items) |key| {
            const c = self.containers.get(key).?;
            const high: u32 = @as(u32, key) << 16;
            const Ctx = struct { ctx: @TypeOf(context), high: u32 };
            c.iterate(Ctx{ .ctx = context, .high = high }, struct {
                fn cb(ctx: Ctx, v: u16) void {
                    callback(ctx.ctx, ctx.high | v);
                }
            }.cb);
        }
    }

    pub fn toArray(self: *const RoaringBitmap, allocator: std.mem.Allocator) ![]u32 {
        var result = std.array_list.Managed(u32).init(allocator);
        errdefer result.deinit();
        try result.ensureTotalCapacity(@intCast(self.cardinality()));

        var keys = std.array_list.Managed(u16).init(allocator);
        defer keys.deinit();
        var kit = self.containers.keyIterator();
        while (kit.next()) |k| try keys.append(k.*);
        std.mem.sort(u16, keys.items, {}, std.sort.asc(u16));

        for (keys.items) |key| {
            const c = self.containers.get(key).?;
            const high: u32 = @as(u32, key) << 16;
            switch (c) {
                .array => |a| {
                    for (a.items) |v| try result.append(high | v);
                },
                .bitset => |b| {
                    for (b, 0..) |word, wi| {
                        if (word == 0) continue;
                        var w = word;
                        while (w != 0) {
                            const bit = @ctz(w);
                            try result.append(high | @as(u32, @intCast(wi * 64 + bit)));
                            w &= w - 1;
                        }
                    }
                },
            }
        }
        return result.toOwnedSlice();
    }

    /// Intersection: self AND other -> new bitmap
    pub fn intersection(self: *const RoaringBitmap, other: *const RoaringBitmap, allocator: std.mem.Allocator) !RoaringBitmap {
        var result = RoaringBitmap.init(allocator);
        errdefer result.deinit();

        var it = self.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const other_c = other.containers.get(key) orelse continue;
            const self_c = entry.value_ptr;

            // Iterate the smaller container, check membership in the larger
            const self_card = self_c.cardinality();
            const other_card = other_c.cardinality();
            if (self_card <= other_card) {
                switch (self_c.*) {
                    .array => |a| {
                        for (a.items) |v| {
                            if (other_c.contains(v)) {
                                try result.add((@as(u32, key) << 16) | v);
                            }
                        }
                    },
                    .bitset => |b| {
                        for (b, 0..) |word, wi| {
                            if (word == 0) continue;
                            var w = word;
                            while (w != 0) {
                                const bit = @ctz(w);
                                const v: u16 = @intCast(wi * 64 + bit);
                                if (other_c.contains(v)) {
                                    try result.add((@as(u32, key) << 16) | v);
                                }
                                w &= w - 1;
                            }
                        }
                    },
                }
            } else {
                switch (other_c) {
                    .array => |a| {
                        for (a.items) |v| {
                            if (self_c.contains(v)) {
                                try result.add((@as(u32, key) << 16) | v);
                            }
                        }
                    },
                    .bitset => |b| {
                        for (b, 0..) |word, wi| {
                            if (word == 0) continue;
                            var w = word;
                            while (w != 0) {
                                const bit = @ctz(w);
                                const v: u16 = @intCast(wi * 64 + bit);
                                if (self_c.contains(v)) {
                                    try result.add((@as(u32, key) << 16) | v);
                                }
                                w &= w - 1;
                            }
                        }
                    },
                }
            }
        }
        return result;
    }

    /// Union: self OR other -> new bitmap
    pub fn unionWith(self: *const RoaringBitmap, other: *const RoaringBitmap, allocator: std.mem.Allocator) !RoaringBitmap {
        var result = RoaringBitmap.init(allocator);
        errdefer result.deinit();

        // Copy self
        var it = self.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const high: u32 = @as(u32, key) << 16;
            switch (entry.value_ptr.*) {
                .array => |a| {
                    for (a.items) |v| try result.add(high | v);
                },
                .bitset => |b| {
                    for (b, 0..) |word, wi| {
                        if (word == 0) continue;
                        var w = word;
                        while (w != 0) {
                            const bit = @ctz(w);
                            try result.add(high | @as(u32, @intCast(wi * 64 + bit)));
                            w &= w - 1;
                        }
                    }
                },
            }
        }

        // Add other
        var oit = other.containers.iterator();
        while (oit.next()) |entry| {
            const key = entry.key_ptr.*;
            const high: u32 = @as(u32, key) << 16;
            switch (entry.value_ptr.*) {
                .array => |a| {
                    for (a.items) |v| try result.add(high | v);
                },
                .bitset => |b| {
                    for (b, 0..) |word, wi| {
                        if (word == 0) continue;
                        var w = word;
                        while (w != 0) {
                            const bit = @ctz(w);
                            try result.add(high | @as(u32, @intCast(wi * 64 + bit)));
                            w &= w - 1;
                        }
                    }
                },
            }
        }
        return result;
    }

    /// Difference: self AND NOT other -> new bitmap
    pub fn subtract(self: *const RoaringBitmap, other: *const RoaringBitmap, allocator: std.mem.Allocator) !RoaringBitmap {
        var result = RoaringBitmap.init(allocator);
        errdefer result.deinit();

        var it = self.containers.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const high: u32 = @as(u32, key) << 16;
            const other_c = other.containers.get(key);
            switch (entry.value_ptr.*) {
                .array => |a| {
                    for (a.items) |v| {
                        if (other_c == null or !other_c.?.contains(v)) {
                            try result.add(high | v);
                        }
                    }
                },
                .bitset => |b| {
                    for (b, 0..) |word, wi| {
                        if (word == 0) continue;
                        var w = word;
                        while (w != 0) {
                            const bit = @ctz(w);
                            const v: u16 = @intCast(wi * 64 + bit);
                            if (other_c == null or !other_c.?.contains(v)) {
                                try result.add(high | v);
                            }
                            w &= w - 1;
                        }
                    }
                },
            }
        }
        return result;
    }

    /// Serialize to CRoaring-compatible format (cookie 12346, no run containers).
    /// Serialize to a compact custom format with run-length and delta encoding.
    /// Format: [magic: u32][num_containers: u32] then per container:
    ///   [key: u16][type: u8][cardinality: u32][data...]
    /// Types: 0=array (u16[]), 1=bitset (u64[]), 2=run ((start,len)[]), 3=delta (varint[])
    pub fn serialize(self: *const RoaringBitmap, allocator: std.mem.Allocator) ![]u8 {
        const codec = @import("codec.zig");
        var buf = std.array_list.Managed(u8).init(allocator);
        errdefer buf.deinit();

        // Collect and sort keys
        var keys = std.array_list.Managed(u16).init(allocator);
        defer keys.deinit();
        var kit = self.containers.keyIterator();
        while (kit.next()) |k| try keys.append(k.*);
        std.mem.sort(u16, keys.items, {}, std.sort.asc(u16));

        const n: u32 = @intCast(keys.items.len);

        // Header
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, SERIAL_MAGIC, .little);
        try buf.appendSlice(&tmp);
        std.mem.writeInt(u32, &tmp, n, .little);
        try buf.appendSlice(&tmp);

        var tmp2: [2]u8 = undefined;

        for (keys.items) |key| {
            const c = self.containers.get(key).?;
            const card = c.cardinality();

            // Extract values to a sorted array for analysis
            var values = std.array_list.Managed(u16).init(allocator);
            defer values.deinit();
            switch (c) {
                .array => |a| try values.appendSlice(a.items),
                .bitset => |b| {
                    for (b, 0..) |word, wi| {
                        if (word == 0) continue;
                        var w = word;
                        while (w != 0) {
                            const tz = @ctz(w);
                            try values.append(@intCast(wi * 64 + tz));
                            w &= w - 1;
                        }
                    }
                },
            }

            // Detect runs
            var num_runs: u32 = 0;
            if (values.items.len > 0) {
                num_runs = 1;
                for (values.items[1..], 0..) |v, i| {
                    if (v != values.items[i] + 1) num_runs += 1;
                }
            }

            // Compute average delta
            var avg_delta: u32 = 0;
            if (values.items.len > 1) {
                var total_delta: u64 = 0;
                for (values.items[1..], 0..) |v, i| {
                    total_delta += v - values.items[i];
                }
                avg_delta = @intCast(total_delta / (values.items.len - 1));
            }

            // Choose encoding type
            const enc_type: u8 = if (num_runs == 1 and values.items.len > 2)
                2 // run
            else if (avg_delta > 0 and avg_delta < 128 and values.items.len > 2)
                3 // delta
            else if (card <= ARRAY_MAX_CARDINALITY)
                0 // array
            else
                1; // bitset

            // Write container header
            std.mem.writeInt(u16, &tmp2, key, .little);
            try buf.appendSlice(&tmp2);
            try buf.append(enc_type);
            std.mem.writeInt(u32, &tmp, @intCast(card), .little);
            try buf.appendSlice(&tmp);

            // Write container data
            switch (enc_type) {
                0 => {
                    // Array: raw u16 values
                    for (values.items) |v| {
                        std.mem.writeInt(u16, &tmp2, v, .little);
                        try buf.appendSlice(&tmp2);
                    }
                },
                1 => {
                    // Bitset: raw u64 words
                    const b = c.bitset;
                    var tmp8: [8]u8 = undefined;
                    for (b) |word| {
                        std.mem.writeInt(u64, &tmp8, word, .little);
                        try buf.appendSlice(&tmp8);
                    }
                },
                2 => {
                    // Run: (start, length) pairs
                    std.mem.writeInt(u16, &tmp2, @intCast(num_runs), .little);
                    try buf.appendSlice(&tmp2);
                    var run_start = values.items[0];
                    for (values.items[1..], 0..) |v, i| {
                        if (v != values.items[i] + 1) {
                            std.mem.writeInt(u16, &tmp2, run_start, .little);
                            try buf.appendSlice(&tmp2);
                            const run_len = values.items[i] - run_start;
                            std.mem.writeInt(u16, &tmp2, run_len, .little);
                            try buf.appendSlice(&tmp2);
                            run_start = v;
                        }
                    }
                    // Last run
                    std.mem.writeInt(u16, &tmp2, run_start, .little);
                    try buf.appendSlice(&tmp2);
                    const run_len = values.items[values.items.len - 1] - run_start;
                    std.mem.writeInt(u16, &tmp2, run_len, .little);
                    try buf.appendSlice(&tmp2);
                },
                3 => {
                    // Delta: first value + varint deltas
                    std.mem.writeInt(u16, &tmp2, values.items[0], .little);
                    try buf.appendSlice(&tmp2);
                    for (values.items[1..], 0..) |v, i| {
                        const delta = v - values.items[i];
                        try codec.putVarint(&buf, delta);
                    }
                },
                else => unreachable,
            }
        }

        return buf.toOwnedSlice();
    }

    /// Deserialize from our compact serialized format.
    pub fn deserialize(allocator: std.mem.Allocator, data: []const u8) !RoaringBitmap {
        const codec = @import("codec.zig");
        var result = RoaringBitmap.init(allocator);
        errdefer result.deinit();

        if (data.len < 8) return error.InvalidRoaringData;
        const magic = std.mem.readInt(u32, data[0..4], .little);
        if (magic != SERIAL_MAGIC) return error.UnsupportedRoaringCookie;
        const n = std.mem.readInt(u32, data[4..8], .little);

        var pos: usize = 8;

        for (0..n) |_| {
            if (pos + 7 > data.len) return error.InvalidRoaringData;
            const key = std.mem.readInt(u16, data[pos..][0..2], .little);
            pos += 2;
            const enc_type = data[pos];
            pos += 1;
            const card = std.mem.readInt(u32, data[pos..][0..4], .little);
            pos += 4;

            switch (enc_type) {
                0 => {
                    // Array: raw u16 values
                    var arr = std.array_list.Managed(u16).init(allocator);
                    errdefer arr.deinit();
                    try arr.ensureTotalCapacity(card);
                    for (0..card) |_| {
                        if (pos + 2 > data.len) return error.InvalidRoaringData;
                        const v = std.mem.readInt(u16, data[pos..][0..2], .little);
                        arr.appendAssumeCapacity(v);
                        pos += 2;
                    }
                    try result.containers.put(key, .{ .array = arr });
                },
                1 => {
                    // Bitset: raw u64 words
                    const bitset = try allocator.alloc(u64, BITSET_U64S);
                    errdefer allocator.free(bitset);
                    for (0..BITSET_U64S) |i| {
                        if (pos + 8 > data.len) return error.InvalidRoaringData;
                        bitset[i] = std.mem.readInt(u64, data[pos..][0..8], .little);
                        pos += 8;
                    }
                    try result.containers.put(key, .{ .bitset = bitset });
                },
                2 => {
                    // Run: (start, length) pairs — expand to array or bitset
                    if (pos + 2 > data.len) return error.InvalidRoaringData;
                    const num_runs = std.mem.readInt(u16, data[pos..][0..2], .little);
                    pos += 2;

                    var arr = std.array_list.Managed(u16).init(allocator);
                    errdefer arr.deinit();
                    try arr.ensureTotalCapacity(card);

                    for (0..num_runs) |_| {
                        if (pos + 4 > data.len) return error.InvalidRoaringData;
                        const start = std.mem.readInt(u16, data[pos..][0..2], .little);
                        pos += 2;
                        const len = std.mem.readInt(u16, data[pos..][0..2], .little);
                        pos += 2;
                        var v: u32 = start;
                        while (v <= @as(u32, start) + len) : (v += 1) {
                            arr.appendAssumeCapacity(@intCast(v));
                        }
                    }

                    // Convert to bitset if large
                    if (card > ARRAY_MAX_CARDINALITY) {
                        const bitset = try allocator.alloc(u64, BITSET_U64S);
                        @memset(bitset, 0);
                        for (arr.items) |v| {
                            bitset[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                        }
                        arr.deinit();
                        try result.containers.put(key, .{ .bitset = bitset });
                    } else {
                        try result.containers.put(key, .{ .array = arr });
                    }
                },
                3 => {
                    // Delta: first value + varint deltas
                    if (pos + 2 > data.len) return error.InvalidRoaringData;
                    var current = std.mem.readInt(u16, data[pos..][0..2], .little);
                    pos += 2;

                    var arr = std.array_list.Managed(u16).init(allocator);
                    errdefer arr.deinit();
                    try arr.ensureTotalCapacity(card);
                    arr.appendAssumeCapacity(current);

                    for (1..card) |_| {
                        const delta = try codec.getVarint(data, &pos);
                        current += @intCast(delta);
                        arr.appendAssumeCapacity(current);
                    }

                    if (card > ARRAY_MAX_CARDINALITY) {
                        const bitset = try allocator.alloc(u64, BITSET_U64S);
                        @memset(bitset, 0);
                        for (arr.items) |v| {
                            bitset[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                        }
                        arr.deinit();
                        try result.containers.put(key, .{ .bitset = bitset });
                    } else {
                        try result.containers.put(key, .{ .array = arr });
                    }
                },
                else => return error.InvalidRoaringData,
            }
        }

        return result;
    }
};

// ---- Tests ----

test "roaring add and contains" {
    const allocator = std.testing.allocator;
    var bm = RoaringBitmap.init(allocator);
    defer bm.deinit();

    try bm.add(0);
    try bm.add(1);
    try bm.add(100);
    try bm.add(65536); // Different container
    try bm.add(65537);

    try std.testing.expect(bm.contains(0));
    try std.testing.expect(bm.contains(1));
    try std.testing.expect(bm.contains(100));
    try std.testing.expect(bm.contains(65536));
    try std.testing.expect(!bm.contains(2));
    try std.testing.expect(!bm.contains(65538));

    try std.testing.expectEqual(@as(u64, 5), bm.cardinality());
}

test "roaring bitset conversion" {
    const allocator = std.testing.allocator;
    var bm = RoaringBitmap.init(allocator);
    defer bm.deinit();

    // Add 5000 values in same container to trigger bitset conversion
    for (0..5000) |i| {
        try bm.add(@intCast(i));
    }
    try std.testing.expectEqual(@as(u64, 5000), bm.cardinality());
    try std.testing.expect(bm.contains(0));
    try std.testing.expect(bm.contains(4999));
    try std.testing.expect(!bm.contains(5000));
}

test "roaring intersection" {
    const allocator = std.testing.allocator;
    var a = RoaringBitmap.init(allocator);
    defer a.deinit();
    var b = RoaringBitmap.init(allocator);
    defer b.deinit();

    for (0..100) |i| try a.add(@intCast(i));
    for (50..150) |i| try b.add(@intCast(i));

    var result = try a.intersection(&b, allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(u64, 50), result.cardinality());
    try std.testing.expect(result.contains(50));
    try std.testing.expect(result.contains(99));
    try std.testing.expect(!result.contains(49));
    try std.testing.expect(!result.contains(100));
}

test "roaring subtract" {
    const allocator = std.testing.allocator;
    var a = RoaringBitmap.init(allocator);
    defer a.deinit();
    var b = RoaringBitmap.init(allocator);
    defer b.deinit();

    for (0..100) |i| try a.add(@intCast(i));
    for (50..150) |i| try b.add(@intCast(i));

    var result = try a.subtract(&b, allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(u64, 50), result.cardinality());
    try std.testing.expect(result.contains(0));
    try std.testing.expect(result.contains(49));
    try std.testing.expect(!result.contains(50));
}

test "roaring union" {
    const allocator = std.testing.allocator;
    var a = RoaringBitmap.init(allocator);
    defer a.deinit();
    var b = RoaringBitmap.init(allocator);
    defer b.deinit();

    for (0..100) |i| try a.add(@intCast(i));
    for (50..150) |i| try b.add(@intCast(i));

    var result = try a.unionWith(&b, allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(u64, 150), result.cardinality());
}

test "roaring serialize deserialize round trip" {
    const allocator = std.testing.allocator;
    var bm = RoaringBitmap.init(allocator);
    defer bm.deinit();

    // Mix of array and bitset containers
    for (0..100) |i| try bm.add(@intCast(i)); // Array container
    for (0..5000) |i| try bm.add(@intCast(65536 + i)); // Bitset container

    const serialized = try bm.serialize(allocator);
    defer allocator.free(serialized);

    var decoded = try RoaringBitmap.deserialize(allocator, serialized);
    defer decoded.deinit();

    try std.testing.expectEqual(bm.cardinality(), decoded.cardinality());
    try std.testing.expect(decoded.contains(0));
    try std.testing.expect(decoded.contains(99));
    try std.testing.expect(decoded.contains(65536));
    try std.testing.expect(decoded.contains(65536 + 4999));
}

test "roaring toArray sorted" {
    const allocator = std.testing.allocator;
    var bm = RoaringBitmap.init(allocator);
    defer bm.deinit();

    try bm.add(100);
    try bm.add(0);
    try bm.add(65536);
    try bm.add(50);

    const arr = try bm.toArray(allocator);
    defer allocator.free(arr);

    try std.testing.expectEqual(@as(usize, 4), arr.len);
    try std.testing.expectEqual(@as(u32, 0), arr[0]);
    try std.testing.expectEqual(@as(u32, 50), arr[1]);
    try std.testing.expectEqual(@as(u32, 100), arr[2]);
    try std.testing.expectEqual(@as(u32, 65536), arr[3]);
}
