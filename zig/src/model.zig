const std = @import("std");

pub const AttrScope = enum(u8) {
    Resource = 0,
    Scope = 1,
    DataPoint = 2,

    pub fn fromU8(v: u8) !AttrScope {
        return switch (v) {
            0 => .Resource,
            1 => .Scope,
            2 => .DataPoint,
            else => error.BadAttrScope,
        };
    }

    pub fn prefix(self: AttrScope) []const u8 {
        return switch (self) {
            .Resource => "r_",
            .Scope => "s_",
            .DataPoint => "p_",
        };
    }
};

pub const MetricKind = enum(u8) {
    Gauge = 0,
    Sum = 1,
    Histogram = 2,
    ExponentialHistogram = 3,

    pub fn fromU8(v: u8) !MetricKind {
        return switch (v) {
            0 => .Gauge,
            1 => .Sum,
            2 => .Histogram,
            3 => .ExponentialHistogram,
            else => error.BadMetricKind,
        };
    }

    pub fn isHistogram(self: MetricKind) bool {
        return self == .Histogram or self == .ExponentialHistogram;
    }
};

pub const Temporality = enum(u8) {
    Unspecified = 0,
    Delta = 1,
    Cumulative = 2,

    pub fn fromU8(v: u8) !Temporality {
        return switch (v) {
            0 => .Unspecified,
            1 => .Delta,
            2 => .Cumulative,
            else => error.BadTemporality,
        };
    }
};

pub const AttrKey = struct {
    scope: AttrScope,
    name: []const u8,

    pub fn init(scope: AttrScope, name: []const u8) AttrKey {
        return .{ .scope = scope, .name = name };
    }

    pub fn columnName(self: AttrKey, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ self.scope.prefix(), self.name });
    }

    pub fn eql(a: AttrKey, b: AttrKey) bool {
        return a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
    }

    pub fn order(a: AttrKey, b: AttrKey) std.math.Order {
        if (a.scope != b.scope) {
            return std.math.order(@intFromEnum(a.scope), @intFromEnum(b.scope));
        }
        return std.mem.order(u8, a.name, b.name);
    }
};

pub const AttrValue = struct {
    key: AttrKey,
    value: []const u8,
};

pub const SeriesDescriptor = struct {
    metric_name: []const u8,
    unit: []const u8,
    kind: MetricKind,
    temporality: Temporality,
    is_monotonic: bool,
    attrs: []const AttrValue,

    /// Deterministic cross-block identity (xxh3_64 over the canonical byte encoding).
    /// Uses stack buffer for small descriptors to avoid heap allocation.
    pub fn seriesHash(self: SeriesDescriptor, allocator: std.mem.Allocator) !u64 {
        // Estimate size: metric_name + unit + 3 bytes + 4 bytes + attrs
        var size: usize = 4 + self.metric_name.len + 4 + self.unit.len + 3 + 4;
        for (self.attrs) |a| {
            size += 1 + 4 + a.key.name.len + 4 + a.value.len;
        }

        // Use stack buffer for small descriptors (< 4KB), heap for larger
        var stack_buf: [4096]u8 = undefined;
        const use_stack = size <= 4096;
        const buf = if (use_stack) stack_buf[0..size] else try allocator.alloc(u8, size);
        defer if (!use_stack) allocator.free(buf);

        var pos: usize = 0;

        // Write metric_name
        std.mem.writeInt(u32, buf[pos..][0..4], @intCast(self.metric_name.len), .little);
        pos += 4;
        @memcpy(buf[pos..][0..self.metric_name.len], self.metric_name);
        pos += self.metric_name.len;

        // Write unit
        std.mem.writeInt(u32, buf[pos..][0..4], @intCast(self.unit.len), .little);
        pos += 4;
        @memcpy(buf[pos..][0..self.unit.len], self.unit);
        pos += self.unit.len;

        // Write kind, temporality, is_monotonic
        buf[pos] = @intFromEnum(self.kind);
        buf[pos + 1] = @intFromEnum(self.temporality);
        buf[pos + 2] = @intFromBool(self.is_monotonic);
        pos += 3;

        // Write attr count
        std.mem.writeInt(u32, buf[pos..][0..4], @intCast(self.attrs.len), .little);
        pos += 4;

        // Sort attrs by (scope, name) for canonical ordering.
        // For small attr counts, use insertion sort on a stack array (no heap alloc).
        if (self.attrs.len <= 16) {
            var sorted_stack: [16]AttrValue = undefined;
            const sorted = sorted_stack[0..self.attrs.len];
            @memcpy(sorted, self.attrs);
            // Insertion sort (fast for small n, no allocation)
            for (1..sorted.len) |i| {
                const key = sorted[i];
                var j = i;
                while (j > 0 and AttrKey.order(sorted[j - 1].key, key.key) == .gt) : (j -= 1) {
                    sorted[j] = sorted[j - 1];
                }
                sorted[j] = key;
            }
            for (sorted) |attr| {
                buf[pos] = @intFromEnum(attr.key.scope);
                pos += 1;
                std.mem.writeInt(u32, buf[pos..][0..4], @intCast(attr.key.name.len), .little);
                pos += 4;
                @memcpy(buf[pos..][0..attr.key.name.len], attr.key.name);
                pos += attr.key.name.len;
                std.mem.writeInt(u32, buf[pos..][0..4], @intCast(attr.value.len), .little);
                pos += 4;
                @memcpy(buf[pos..][0..attr.value.len], attr.value);
                pos += attr.value.len;
            }
        } else {
            const sorted = try allocator.dupe(AttrValue, self.attrs);
            defer allocator.free(sorted);
            std.mem.sort(AttrValue, sorted, {}, struct {
                fn lessThan(_: void, a: AttrValue, b: AttrValue) bool {
                    return AttrKey.order(a.key, b.key) == .lt;
                }
            }.lessThan);
            for (sorted) |attr| {
                buf[pos] = @intFromEnum(attr.key.scope);
                pos += 1;
                std.mem.writeInt(u32, buf[pos..][0..4], @intCast(attr.key.name.len), .little);
                pos += 4;
                @memcpy(buf[pos..][0..attr.key.name.len], attr.key.name);
                pos += attr.key.name.len;
                std.mem.writeInt(u32, buf[pos..][0..4], @intCast(attr.value.len), .little);
                pos += 4;
                @memcpy(buf[pos..][0..attr.value.len], attr.value);
                pos += attr.value.len;
            }
        }

        return std.hash.XxHash3.hash(0, buf[0..pos]);
    }
};

fn putStr(buf: *std.array_list.Managed(u8), s: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(s.len), .little);
    try buf.appendSlice(&len_buf);
    try buf.appendSlice(s);
}

pub const Sample = struct {
    timestamp_ns: i64,
    value: f64,
};

pub const EXP_SCALE_MIN: i32 = -10;
pub const EXP_SCALE_MAX: i32 = 20;

pub const HistogramSample = struct {
    start_timestamp_ns: i64,
    timestamp_ns: i64,
    count: u64,
    sum: ?f64,
    min: ?f64,
    max: ?f64,
    explicit_bounds: []const f64,
    bucket_counts: []const u64,

    pub fn validate(self: HistogramSample) !void {
        if (self.bucket_counts.len != self.explicit_bounds.len + 1) {
            return error.InvalidHistogram;
        }
        for (self.explicit_bounds) |b| {
            if (!std.math.isFinite(b)) return error.InvalidHistogram;
        }
        for (self.explicit_bounds[0 .. self.explicit_bounds.len - 1], self.explicit_bounds[1..]) |a, b| {
            if (a >= b) return error.InvalidHistogram;
        }
    }
};

pub const ExpBuckets = struct {
    offset: i32,
    counts: []const u64,
};

pub const ExpHistogramSample = struct {
    start_timestamp_ns: i64,
    timestamp_ns: i64,
    count: u64,
    sum: ?f64,
    min: ?f64,
    max: ?f64,
    scale: i32,
    zero_count: u64,
    zero_threshold: f64,
    positive: ExpBuckets,
    negative: ExpBuckets,

    pub fn validate(self: ExpHistogramSample) !void {
        if (self.scale < EXP_SCALE_MIN or self.scale > EXP_SCALE_MAX) {
            return error.InvalidHistogram;
        }
        if (!std.math.isFinite(self.zero_threshold) or self.zero_threshold < 0.0) {
            return error.InvalidHistogram;
        }
    }
};

// ---- Tests ----

test "attr scope prefix" {
    try std.testing.expectEqualStrings("r_", AttrScope.Resource.prefix());
    try std.testing.expectEqualStrings("s_", AttrScope.Scope.prefix());
    try std.testing.expectEqualStrings("p_", AttrScope.DataPoint.prefix());
}

test "series hash is deterministic" {
    const allocator = std.testing.allocator;
    const attrs = [_]AttrValue{
        .{ .key = AttrKey.init(.Resource, "host"), .value = "a" },
        .{ .key = AttrKey.init(.Resource, "region"), .value = "us-east" },
    };
    const d = SeriesDescriptor{
        .metric_name = "cpu",
        .unit = "1",
        .kind = .Gauge,
        .temporality = .Unspecified,
        .is_monotonic = false,
        .attrs = &attrs,
    };
    const h1 = try d.seriesHash(allocator);
    const h2 = try d.seriesHash(allocator);
    try std.testing.expectEqual(h1, h2);
}

test "series hash distinguishes scopes" {
    const allocator = std.testing.allocator;
    const attrs_r = [_]AttrValue{.{ .key = AttrKey.init(.Resource, "k"), .value = "v" }};
    const attrs_dp = [_]AttrValue{.{ .key = AttrKey.init(.DataPoint, "k"), .value = "v" }};
    const d_r = SeriesDescriptor{
        .metric_name = "m",
        .unit = "1",
        .kind = .Gauge,
        .temporality = .Unspecified,
        .is_monotonic = false,
        .attrs = &attrs_r,
    };
    const d_dp = SeriesDescriptor{
        .metric_name = "m",
        .unit = "1",
        .kind = .Gauge,
        .temporality = .Unspecified,
        .is_monotonic = false,
        .attrs = &attrs_dp,
    };
    const h_r = try d_r.seriesHash(allocator);
    const h_dp = try d_dp.seriesHash(allocator);
    try std.testing.expect(h_r != h_dp);
}
