const std = @import("std");
const model = @import("model.zig");

pub const STEP_NS: i64 = 15_000_000_000;
pub const T0_NS: i64 = 1_767_225_600_000_000_000;

/// Timestamp generation patterns for testing optimization generalization.
pub const TimestampPattern = enum {
    /// Original benchmark pattern: modular arithmetic jitter (3 distinct DoD values).
    benchmark,
    /// Sparse scrapes: 60s intervals with large random gaps (simulates missed scrapes).
    sparse,
    /// Irregular: random 5-30s intervals with uniform random jitter.
    irregular,
    /// Random walk: timestamps drift randomly, no fixed interval.
    random_walk,
    /// Perfectly regular: no jitter at all (0 distinct DoD values).
    perfect,
};

var current_pattern: TimestampPattern = .benchmark;

pub fn setPattern(p: TimestampPattern) void {
    current_pattern = p;
}

pub fn getPattern() TimestampPattern {
    return current_pattern;
}

/// Simple xorshift PRNG for deterministic randomness.
const Prng = struct {
    state: u64,

    fn init(seed: u64) Prng {
        return .{ .state = seed | 1 };
    }

    fn next(self: *Prng) u64 {
        var x = self.state;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.state = x;
        return x;
    }

    fn range(self: *Prng, lo: u64, hi: u64) u64 {
        return lo + self.next() % (hi - lo + 1);
    }
};

const METRICS = [8][]const u8{
    "container_cpu_usage_seconds",
    "container_memory_working_set_bytes",
    "http_server_request_duration_ms",
    "http_server_requests_total",
    "node_network_receive_bytes",
    "node_filesystem_free_bytes",
    "runtime_gc_pause_ns",
    "otel_exporter_queue_size",
};

const SERVICES: u64 = 50;
const NAMESPACES: u64 = 20;
const CLUSTERS: u64 = 5;
const NODES: u64 = 200;

pub const Config = struct {
    series: usize,
    samples_per_series: usize,
};

/// Build the descriptor for series `i`: 5 dense resource keys + 2 scope keys.
/// Caller owns the returned descriptor's memory (attrs array and strings).
pub fn descriptor(allocator: std.mem.Allocator, i: u64) !model.SeriesDescriptor {
    const attrs = try allocator.alloc(model.AttrValue, 7);
    errdefer allocator.free(attrs);

    // k8s.cluster.name = c{i % 5}
    attrs[0] = .{
        .key = .{ .scope = .Resource, .name = try allocator.dupe(u8, "k8s.cluster.name") },
        .value = try std.fmt.allocPrint(allocator, "c{d}", .{i % CLUSTERS}),
    };
    // k8s.namespace.name = ns-{i % 20:02}
    attrs[1] = .{
        .key = .{ .scope = .Resource, .name = try allocator.dupe(u8, "k8s.namespace.name") },
        .value = try std.fmt.allocPrint(allocator, "ns-{d:0>2}", .{i % NAMESPACES}),
    };
    // service.name = svc-{i % 50:02}
    attrs[2] = .{
        .key = .{ .scope = .Resource, .name = try allocator.dupe(u8, "service.name") },
        .value = try std.fmt.allocPrint(allocator, "svc-{d:0>2}", .{i % SERVICES}),
    };
    // k8s.node.name = node-{i % 200:03}
    attrs[3] = .{
        .key = .{ .scope = .Resource, .name = try allocator.dupe(u8, "k8s.node.name") },
        .value = try std.fmt.allocPrint(allocator, "node-{d:0>3}", .{i % NODES}),
    };
    // k8s.pod.name = svc-{i%50:02}-pod-{i:07}
    attrs[4] = .{
        .key = .{ .scope = .Resource, .name = try allocator.dupe(u8, "k8s.pod.name") },
        .value = try std.fmt.allocPrint(allocator, "svc-{d:0>2}-pod-{d:0>7}", .{ i % SERVICES, i }),
    };
    // otel.scope.name = lib-{i % 8}
    attrs[5] = .{
        .key = .{ .scope = .Scope, .name = try allocator.dupe(u8, "otel.scope.name") },
        .value = try std.fmt.allocPrint(allocator, "lib-{d}", .{i % 8}),
    };
    // otel.scope.version = 1.{i % 4}
    attrs[6] = .{
        .key = .{ .scope = .Scope, .name = try allocator.dupe(u8, "otel.scope.version") },
        .value = try std.fmt.allocPrint(allocator, "1.{d}", .{i % 4}),
    };

    return .{
        .metric_name = METRICS[(i % 8)],
        .unit = "1",
        .kind = .Gauge,
        .temporality = .Unspecified,
        .is_monotonic = false,
        .attrs = attrs,
    };
}

pub fn freeDescriptor(allocator: std.mem.Allocator, desc: *model.SeriesDescriptor) void {
    for (desc.attrs) |a| {
        allocator.free(a.key.name);
        allocator.free(a.value);
    }
    allocator.free(desc.attrs);
}

/// Generate `n` samples for series `i` with deterministic jitter (same as Rust).
pub fn samples(allocator: std.mem.Allocator, i: u64, n: usize) ![]model.Sample {
    const out = try allocator.alloc(model.Sample, n);
    var list = std.array_list.Managed(model.Sample).initCapacity(allocator, n) catch unreachable;
    defer list.deinit();
    samplesInto(&list, i, n) catch unreachable;
    @memcpy(out, list.items);
    return out;
}

/// Generate samples into an existing ArrayList (avoids per-call allocation).
/// Supports multiple timestamp patterns for testing generalization.
pub fn samplesInto(out: *std.array_list.Managed(model.Sample), i: u64, n: usize) !void {
    try out.ensureUnusedCapacity(n);
    var prng = Prng.init(i *% 0x9E3779B97F4A7C15 +% 0x1234567);
    var ts: i64 = T0_NS;

    for (0..n) |j| {
        const j_u64: u64 = @intCast(j);
        var timestamp_ns: i64 = undefined;

        switch (current_pattern) {
            .benchmark => {
                const jitter = ((i *% 2_654_435_761 +% (j_u64 *% 40_503)) % 1_000) * 1_000_000;
                timestamp_ns = T0_NS + @as(i64, @intCast(j)) * STEP_NS + @as(i64, @intCast(jitter));
            },
            .sparse => {
                // 60s base interval with random 0-120s additional gap (missed scrapes).
                // First sample at T0, then irregular gaps.
                if (j == 0) {
                    ts = T0_NS + @as(i64, @intCast(prng.range(0, 5_000_000_000)));
                } else {
                    const gap = 60_000_000_000 + @as(i64, @intCast(prng.range(0, 120_000_000_000)));
                    ts += gap;
                }
                timestamp_ns = ts;
            },
            .irregular => {
                // Random 5-30s intervals with uniform random jitter up to 2s.
                if (j == 0) {
                    ts = T0_NS;
                } else {
                    const interval = prng.range(5_000_000_000, 30_000_000_000);
                    const jitter = prng.range(0, 2_000_000_000);
                    ts += @as(i64, @intCast(interval + jitter));
                }
                timestamp_ns = ts;
            },
            .random_walk => {
                // Random walk: each step is -10s to +50s from previous.
                if (j == 0) {
                    ts = T0_NS;
                } else {
                    const step = @as(i64, @intCast(prng.range(0, 60_000_000_000))) - 10_000_000_000;
                    ts += step;
                    // Ensure monotonicity
                    if (j > 0 and ts <= out.items[out.items.len - 1].timestamp_ns) {
                        ts = out.items[out.items.len - 1].timestamp_ns + 1_000_000;
                    }
                }
                timestamp_ns = ts;
            },
            .perfect => {
                // Perfectly regular: exactly 15s intervals, zero jitter.
                timestamp_ns = T0_NS + @as(i64, @intCast(j)) * STEP_NS;
            },
        }

        out.appendAssumeCapacity(.{
            .timestamp_ns = timestamp_ns,
            .value = @as(f64, @floatFromInt(i)) * 0.5 + @as(f64, @floatFromInt(j)) * 0.25,
        });
    }
}
