const std = @import("std");
const tmb = @import("tmb.zig");
const model = @import("model.zig");
const generator = @import("generator.zig");
const store = @import("store.zig");
const Timer = @import("timer.zig").Timer;

const FmtBytesResult = struct { buf: [32]u8, len: usize };

fn fmtBytes(n: u64) FmtBytesResult {
    var result: FmtBytesResult = undefined;
    const s = if (n >= 1_000_000_000)
        std.fmt.bufPrint(&result.buf, "{d:.2} GB", .{@as(f64, @floatFromInt(n)) / 1e9}) catch unreachable
    else if (n >= 1_000_000)
        std.fmt.bufPrint(&result.buf, "{d:.2} MB", .{@as(f64, @floatFromInt(n)) / 1e6}) catch unreachable
    else if (n >= 1_000)
        std.fmt.bufPrint(&result.buf, "{d:.2} kB", .{@as(f64, @floatFromInt(n)) / 1e3}) catch unreachable
    else
        std.fmt.bufPrint(&result.buf, "{d} B", .{n}) catch unreachable;
    result.len = s.len;
    return result;
}

fn buildBlock(allocator: std.mem.Allocator, series: usize, samples_per_series: usize) ![]u8 {
    const profile = std.c.getenv("TMB_PROFILE") != null;
    const pattern = generator.getPattern();
    if (profile) {
        std.debug.print("  [pattern] {s}\n", .{@tagName(pattern)});
    }
    var builder = tmb.BlockBuilder.init(allocator);
    errdefer builder.deinit();

    var sample_buf = std.array_list.Managed(model.Sample).init(allocator);
    defer sample_buf.deinit();
    try sample_buf.ensureTotalCapacity(samples_per_series);

    var add_timer = Timer.start();
    var gen_timer = Timer.start();
    var gen_ns: u64 = 0;
    var add_ns: u64 = 0;

    for (0..series) |i| {
        gen_timer.reset();
        var desc = try generator.descriptor(allocator, @intCast(i));
        sample_buf.clearRetainingCapacity();
        try generator.samplesInto(&sample_buf, @intCast(i), samples_per_series);
        if (profile) gen_ns += gen_timer.read();

        gen_timer.reset();
        try builder.add(desc, sample_buf.items);
        generator.freeDescriptor(allocator, &desc);
        if (profile) add_ns += gen_timer.read();
    }
    if (profile) {
        std.debug.print("  [profile] add() total: {d}ms (generator: {d}ms, builder.add: {d}ms)\n", .{
            add_timer.read() / std.time.ns_per_ms,
            gen_ns / std.time.ns_per_ms,
            add_ns / std.time.ns_per_ms,
        });
    }

    var finish_timer = Timer.start();
    const result = try builder.finish();
    if (profile) {
        std.debug.print("  [profile] finish() total: {d}ms\n", .{finish_timer.read() / std.time.ns_per_ms});
    }
    var deinit_timer = Timer.start();
    builder.deinit();
    if (profile) {
        std.debug.print("  [profile] deinit() total: {d}ms\n", .{deinit_timer.read() / std.time.ns_per_ms});
    }
    return result;
}

fn cmdSize(allocator: std.mem.Allocator, series: usize, samples: usize) !void {
    const total_rows = series * samples;

    std.debug.print("dataset: {d} series x {d} samples = {d} rows\n", .{ series, samples, total_rows });
    std.debug.print("\n", .{});

    var timer = Timer.start();
    const tmb_bytes = try buildBlock(allocator, series, samples);
    defer allocator.free(tmb_bytes);
    const tmb_ms = timer.read() / std.time.ns_per_ms;
    const tmb_size = tmb_bytes.len;

    const size_str = fmtBytes(tmb_size);
    std.debug.print(".tmb   : {s} ({d} bytes)  write: {d} ms\n", .{ size_str.buf[0..size_str.len], tmb_size, tmb_ms });
    std.debug.print("\n", .{});

    const bpr_tmb = @as(f64, @floatFromInt(tmb_size)) / @as(f64, @floatFromInt(total_rows));
    std.debug.print("bytes/row:  .tmb={d:.2}\n", .{bpr_tmb});
}

fn cmdScan(allocator: std.mem.Allocator, series: usize, samples: usize) !void {
    std.debug.print("building .tmb block: {d} series x {d} samples ...\n", .{ series, samples });
    var timer = Timer.start();
    const bytes = try buildBlock(allocator, series, samples);
    defer allocator.free(bytes);
    const build_ms = timer.read() / std.time.ns_per_ms;
    const size_str = fmtBytes(bytes.len);
    std.debug.print("  built {s} in {d} ms\n", .{ size_str.buf[0..size_str.len], build_ms });
    std.debug.print("\n", .{});

    var reader = try tmb.BlockReader.open(allocator, bytes);
    defer reader.deinit();

    std.debug.print("  series: {d}, chunks: {d}, keys: {d}\n", .{
        reader.footer.num_series,
        reader.footer.num_chunks,
        reader.tail.keys.len,
    });
    std.debug.print("\n", .{});

    const FilterBench = struct {
        label: []const u8,
        filter: tmb.AttrFilter,
    };

    const filters = [_]FilterBench{
        .{
            .label = "service.name = svc-00",
            .filter = .{ .scope = .Resource, .key = "service.name", .op = .{ .eq = "svc-00" } },
        },
        .{
            .label = "namespace = ns-00",
            .filter = .{ .scope = .Resource, .key = "k8s.namespace.name", .op = .{ .eq = "ns-00" } },
        },
        .{
            .label = "cluster = c0",
            .filter = .{ .scope = .Resource, .key = "k8s.cluster.name", .op = .{ .eq = "c0" } },
        },
        .{
            .label = "service.name =~ svc-0[12]",
            .filter = .{ .scope = .Resource, .key = "service.name", .op = .{ .regex = "svc-0[12]" } },
        },
        .{
            .label = "pod exists",
            .filter = .{ .scope = .Resource, .key = "k8s.pod.name", .op = .exists },
        },
        .{
            .label = "service.name != svc-00",
            .filter = .{ .scope = .Resource, .key = "service.name", .op = .{ .not_eq = "svc-00" } },
        },
    };

    std.debug.print("{s:<40} {s:>10} {s:>10} {s:>10}\n", .{ "filter", "rows", "series", "time" });
    std.debug.print("{s}\n", .{"----------------------------------------------------------------------------"});

    for (filters) |fb| {
        const query_filters = [_]tmb.AttrFilter{fb.filter};
        const query = tmb.ScanQuery{ .attr_filters = &query_filters };

        {
            const rows = try reader.scan(query);
            allocator.free(rows);
        }

        var best_ns: u64 = std.math.maxInt(u64);
        var total_rows: usize = 0;
        var unique_series = std.AutoHashMap(u64, void).init(allocator);
        defer unique_series.deinit();

        for (0..3) |_| {
            var t = Timer.start();
            const rows = try reader.scan(query);
            const elapsed = t.read();
            best_ns = @min(best_ns, elapsed);
            total_rows = rows.len;
            unique_series.clearRetainingCapacity();
            for (rows) |row| {
                try unique_series.put(row.series_hash, {});
            }
            allocator.free(rows);
        }

        const best_ms = @as(f64, @floatFromInt(best_ns)) / std.time.ns_per_ms;
        std.debug.print("{s:<40} {d:>10} {d:>10} {d:>8.1} ms\n", .{
            fb.label,
            total_rows,
            unique_series.count(),
            best_ms,
        });
    }
}

fn cmdStore(allocator: std.mem.Allocator, series: usize, samples: usize) !void {
    const path = "/tmp/tmb_store_bench.tmb";
    defer _ = std.c.unlink(path);

    std.debug.print("=== Store Benchmark: {d} series x {d} samples ===\n\n", .{ series, samples });

    // Build block and write to disk
    std.debug.print("Building block...\n", .{});
    var build_timer = Timer.start();
    const bytes = try buildBlock(allocator, series, samples);
    defer allocator.free(bytes);
    const build_ms = build_timer.read() / std.time.ns_per_ms;

    // Write to disk
    {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch unreachable;
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        if (fd < 0) return error.OpenFailed;
        defer _ = std.c.close(fd);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }

    const size_str = fmtBytes(bytes.len);
    std.debug.print("  {s} ({d} bytes) in {d}ms\n\n", .{ size_str.buf[0..size_str.len], bytes.len, build_ms });

    // --- Test 1: In-memory open() (baseline) ---
    std.debug.print("--- In-memory open() ---\n", .{});
    {
        var t = Timer.start();
        var reader = try tmb.BlockReader.open(allocator, bytes);
        const open_ms = t.read() / std.time.ns_per_ms;
        defer reader.deinit();

        t.reset();
        const rows = try reader.scan(.{});
        const scan_ms = t.read() / std.time.ns_per_ms;
        defer allocator.free(rows);

        std.debug.print("  open: {d}ms  scan(all): {d}ms  rows: {d}\n", .{ open_ms, scan_ms, rows.len });
    }

    // --- Test 2: Disk openStore() — lazy, full scan ---
    std.debug.print("\n--- Disk openStore() lazy, full scan ---\n", .{});
    {
        var fs = try store.FileStore.openPath(path);
        defer fs.deinit();
        var counting = store.CountingStore.init(fs.store());

        var t = Timer.start();
        var reader = try tmb.BlockReader.openStore(allocator, counting.store());
        const open_ms = t.read() / std.time.ns_per_ms;
        defer reader.deinit();

        const open_snap = counting.snapshot();
        counting.reset();

        t.reset();
        const rows = try reader.scan(.{});
        const scan_ms = t.read() / std.time.ns_per_ms;
        defer allocator.free(rows);

        const scan_snap = counting.snapshot();

        std.debug.print("  open: {d}ms ({d} GETs, {d} bytes)\n", .{ open_ms, open_snap.gets, open_snap.bytes });
        std.debug.print("  scan: {d}ms ({d} GETs, {d} bytes)  rows: {d}\n", .{ scan_ms, scan_snap.gets, scan_snap.bytes, rows.len });
    }

    // --- Test 3: Disk openStore() — lazy, selective scan ---
    std.debug.print("\n--- Disk openStore() lazy, selective scan (svc-00) ---\n", .{});
    {
        var fs = try store.FileStore.openPath(path);
        defer fs.deinit();
        var counting = store.CountingStore.init(fs.store());

        var reader = try tmb.BlockReader.openStore(allocator, counting.store());
        defer reader.deinit();
        counting.reset();

        const query_filters = [_]tmb.AttrFilter{
            .{ .scope = .Resource, .key = "service.name", .op = .{ .eq = "svc-00" } },
        };
        const query = tmb.ScanQuery{ .attr_filters = &query_filters };

        var t = Timer.start();
        const rows = try reader.scan(query);
        const scan_ms = t.read() / std.time.ns_per_ms;
        defer allocator.free(rows);

        const snap = counting.snapshot();
        const pct = @as(f64, @floatFromInt(snap.bytes)) / @as(f64, @floatFromInt(bytes.len)) * 100.0;

        std.debug.print("  scan: {d}ms ({d} GETs, {d} bytes = {d:.1}% of file)  rows: {d}\n", .{
            scan_ms, snap.gets, snap.bytes, pct, rows.len,
        });
    }

    // --- Test 4: Simulated S3 (1ms latency per GET) — full scan ---
    std.debug.print("\n--- Simulated S3 (1ms/GET), full scan ---\n", .{});
    {
        var fs = try store.FileStore.openPath(path);
        defer fs.deinit();
        var latency = store.LatencyStore.init(fs.store(), 1 * std.time.ns_per_ms);
        var counting = store.CountingStore.init(latency.store());

        var t = Timer.start();
        var reader = try tmb.BlockReader.openStore(allocator, counting.store());
        const open_ms = t.read() / std.time.ns_per_ms;
        defer reader.deinit();

        const open_snap = counting.snapshot();
        counting.reset();

        t.reset();
        const rows = try reader.scan(.{});
        const scan_ms = t.read() / std.time.ns_per_ms;
        defer allocator.free(rows);

        const scan_snap = counting.snapshot();

        std.debug.print("  open: {d}ms ({d} GETs)\n", .{ open_ms, open_snap.gets });
        std.debug.print("  scan: {d}ms ({d} GETs)  rows: {d}\n", .{ scan_ms, scan_snap.gets, rows.len });
        std.debug.print("  -> {d} GETs x 1ms = {d}ms latency overhead\n", .{ scan_snap.gets, scan_snap.gets });
    }

    // --- Test 5: Simulated S3 (1ms latency per GET) — selective scan ---
    std.debug.print("\n--- Simulated S3 (1ms/GET), selective scan (svc-00) ---\n", .{});
    {
        var fs = try store.FileStore.openPath(path);
        defer fs.deinit();
        var latency = store.LatencyStore.init(fs.store(), 1 * std.time.ns_per_ms);
        var counting = store.CountingStore.init(latency.store());

        var reader = try tmb.BlockReader.openStore(allocator, counting.store());
        defer reader.deinit();
        counting.reset();

        const query_filters = [_]tmb.AttrFilter{
            .{ .scope = .Resource, .key = "service.name", .op = .{ .eq = "svc-00" } },
        };
        const query = tmb.ScanQuery{ .attr_filters = &query_filters };

        var t = Timer.start();
        const rows = try reader.scan(query);
        const scan_ms = t.read() / std.time.ns_per_ms;
        defer allocator.free(rows);

        const snap = counting.snapshot();

        std.debug.print("  scan: {d}ms ({d} GETs)  rows: {d}\n", .{ scan_ms, snap.gets, rows.len });
        std.debug.print("  -> {d} GETs x 1ms = {d}ms latency overhead\n", .{ snap.gets, snap.gets });
    }

    std.debug.print("\n=== Done ===\n", .{});
}

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = if (std.c.getenv("TMB_USE_GPA") != null)
        gpa.allocator()
    else
        std.heap.c_allocator;

    const raw_args = init.args.vector;

    if (raw_args.len < 2) {
        std.debug.print("usage: {s} <size|scan|store> [--series=N] [--samples=N] [--pattern=P]\n", .{std.mem.span(raw_args[0])});
        std.debug.print("\npatterns: benchmark, sparse, irregular, random_walk, perfect\n", .{});
        return;
    }

    const command = std.mem.span(raw_args[1]);
    var series: usize = 100_000;
    var samples: usize = 240;

    for (raw_args[2..]) |raw_arg| {
        const arg = std.mem.span(raw_arg);
        if (std.mem.startsWith(u8, arg, "--series=")) {
            series = std.fmt.parseInt(usize, arg["--series=".len..], 10) catch 100_000;
        } else if (std.mem.startsWith(u8, arg, "--samples=")) {
            samples = std.fmt.parseInt(usize, arg["--samples=".len..], 10) catch 240;
        } else if (std.mem.startsWith(u8, arg, "--pattern=")) {
            const p = arg["--pattern=".len..];
            if (std.mem.eql(u8, p, "benchmark")) {
                generator.setPattern(.benchmark);
            } else if (std.mem.eql(u8, p, "sparse")) {
                generator.setPattern(.sparse);
            } else if (std.mem.eql(u8, p, "irregular")) {
                generator.setPattern(.irregular);
            } else if (std.mem.eql(u8, p, "random_walk")) {
                generator.setPattern(.random_walk);
            } else if (std.mem.eql(u8, p, "perfect")) {
                generator.setPattern(.perfect);
            } else {
                std.debug.print("unknown pattern: {s}\n", .{p});
                return;
            }
        }
    }

    if (std.mem.eql(u8, command, "size")) {
        try cmdSize(allocator, series, samples);
    } else if (std.mem.eql(u8, command, "scan")) {
        try cmdScan(allocator, series, samples);
    } else if (std.mem.eql(u8, command, "store")) {
        try cmdStore(allocator, series, samples);
    } else {
        std.debug.print("unknown command: {s}\n", .{command});
    }
}
