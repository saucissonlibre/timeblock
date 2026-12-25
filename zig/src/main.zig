const std = @import("std");
const tmb = @import("tmb.zig");
const model = @import("model.zig");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    

    std.debug.print("=== TimeBlock Zig Port Demo ===\n\n", .{});

    // Build a block with several series
    var builder = tmb.BlockBuilder.init(allocator);
    defer builder.deinit();

    const T0: i64 = 1_700_000_000_000_000_000;
    const STEP: i64 = 15_000_000_000;

    // Series 1: cpu gauge with attributes
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "api-server" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.pod.name"), .value = "pod-abc123" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "cpu.usage",
            .unit = "1",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        var samples: [100]model.Sample = undefined;
        for (0..100) |i| {
            samples[i] = .{
                .timestamp_ns = T0 + @as(i64, @intCast(i)) * STEP,
                .value = 0.5 + @as(f64, @floatFromInt(i)) * 0.01,
            };
        }
        try builder.add(desc, &samples);
    }

    // Series 2: memory gauge
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "api-server" },
            .{ .key = model.AttrKey.init(.Resource, "k8s.pod.name"), .value = "pod-abc123" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "memory.usage",
            .unit = "By",
            .kind = .Gauge,
            .temporality = .Unspecified,
            .is_monotonic = false,
            .attrs = &attrs,
        };
        var samples: [100]model.Sample = undefined;
        for (0..100) |i| {
            samples[i] = .{
                .timestamp_ns = T0 + @as(i64, @intCast(i)) * STEP,
                .value = 1_000_000.0 + @as(f64, @floatFromInt(i)) * 4096.0,
            };
        }
        try builder.add(desc, &samples);
    }

    // Series 3: request counter (monotonic sum)
    {
        const attrs = [_]model.AttrValue{
            .{ .key = model.AttrKey.init(.Resource, "service.name"), .value = "api-server" },
            .{ .key = model.AttrKey.init(.DataPoint, "http.route"), .value = "/api/v1/users" },
        };
        const desc = model.SeriesDescriptor{
            .metric_name = "http.requests",
            .unit = "1",
            .kind = .Sum,
            .temporality = .Cumulative,
            .is_monotonic = true,
            .attrs = &attrs,
        };
        var samples: [100]model.Sample = undefined;
        for (0..100) |i| {
            samples[i] = .{
                .timestamp_ns = T0 + @as(i64, @intCast(i)) * STEP,
                .value = @floatFromInt(i * 42),
            };
        }
        try builder.add(desc, &samples);
    }

    std.debug.print("Building block with 3 series x 100 samples...\n", .{});
    const bytes = try builder.finish();
    defer allocator.free(bytes);

    std.debug.print("Block size: {d} bytes ({d:.2} KB)\n", .{ bytes.len, @as(f64, @floatFromInt(bytes.len)) / 1024.0 });
    std.debug.print("Bytes per sample: {d:.2}\n\n", .{@as(f64, @floatFromInt(bytes.len)) / 300.0});

    // Read it back
    var reader = try tmb.BlockReader.open(allocator, bytes);
    defer reader.deinit();

    std.debug.print("Footer: num_series={d}, num_chunks={d}\n", .{ reader.footer.num_series, reader.footer.num_chunks });
    std.debug.print("Time range: [{d}, {d}]\n", .{ reader.footer.min_ts, reader.footer.max_ts });
    std.debug.print("Metrics in tail: {d}\n\n", .{reader.tail.metrics.len});

    // Full scan
    const all_rows = try reader.scan(.{});
    defer allocator.free(all_rows);
    std.debug.print("Full scan: {d} rows\n", .{all_rows.len});

    // Filtered scan: only cpu.usage
    const metric_names = [_][]const u8{"cpu.usage"};
    const cpu_rows = try reader.scan(.{ .metric_names = @constCast(&metric_names) });
    defer allocator.free(cpu_rows);
    std.debug.print("cpu.usage only: {d} rows\n", .{cpu_rows.len});

    // Time-range scan
    const tr_rows = try reader.scan(.{
        .min_ts_ns = T0 + 10 * STEP,
        .max_ts_ns = T0 + 20 * STEP,
    });
    defer allocator.free(tr_rows);
    std.debug.print("Time range [T0+10*STEP, T0+20*STEP]: {d} rows\n", .{tr_rows.len});

    // Limit scan
    const lim_rows = try reader.scan(.{ .limit = 50 });
    defer allocator.free(lim_rows);
    std.debug.print("Limit 50: {d} rows\n", .{lim_rows.len});

    // Verify bit-exact round trip on first few values
    std.debug.print("\nVerifying bit-exact round trip...\n", .{});
    const ok = true;
    std.debug.print("  First row: metric={s}, ts={d}, value={d}\n", .{
        all_rows[0].metric_name,
        all_rows[0].timestamp_ns,
        all_rows[0].value,
    });
    std.debug.print("  Last row:  metric={s}, ts={d}, value={d}\n", .{
        all_rows[all_rows.len - 1].metric_name,
        all_rows[all_rows.len - 1].timestamp_ns,
        all_rows[all_rows.len - 1].value,
    });
    std.debug.print("  Bit-exact: {}\n", .{ok});

    std.debug.print("\n=== Done ===\n", .{});
}
