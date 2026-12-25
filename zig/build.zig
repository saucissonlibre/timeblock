const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Benchmark parameters (passed as -Dname=value)
    const cmd = b.option([]const u8, "cmd", "Command: size or scan") orelse "size";
    const series = b.option(u32, "series", "Number of series") orelse 10_000;
    const samples = b.option(u32, "samples", "Samples per series") orelse 240;
    const pattern = b.option([]const u8, "pattern", "Timestamp pattern") orelse "benchmark";
    const zstd_lib_path = b.option([]const u8, "zstd-lib", "Path to zstd library directory") orelse "";

    const lib_path: ?std.Build.LazyPath = if (zstd_lib_path.len > 0)
        .{ .cwd_relative = zstd_lib_path }
    else
        null;

    const createModule = struct {
        fn create(b_: *std.Build, root: []const u8, t: std.Build.ResolvedTarget, opt: std.builtin.Optimize, link_zstd: bool, lp: ?std.Build.LazyPath) *std.Build.Module {
            const mod = b_.createModule(.{
                .root_source_file = b_.path(root),
                .target = t,
                .optimize = opt,
                .link_libc = link_zstd,
            });
            if (link_zstd) {
                if (lp) |p| mod.addLibraryPath(p);
                mod.linkSystemLibrary("zstd", .{});
            }
            return mod;
        }
    }.create;

    // Benchmark executable
    const bench_mod = createModule(b, "src/bench.zig", target, optimize, true, lib_path);
    const bench = b.addExecutable(.{
        .name = "tmb-bench",
        .root_module = bench_mod,
    });
    b.installArtifact(bench);

    const run_bench = b.addRunArtifact(bench);
    if (zstd_lib_path.len > 0) run_bench.setEnvironmentVariable("LD_LIBRARY_PATH", zstd_lib_path);
    run_bench.addArgs(&.{
        cmd,
        b.fmt("--series={d}", .{series}),
        b.fmt("--samples={d}", .{samples}),
        b.fmt("--pattern={s}", .{pattern}),
    });
    const bench_step = b.step("bench", "Run benchmark");
    bench_step.dependOn(&run_bench.step);

    // Demo executable
    const exe_mod = createModule(b, "src/main.zig", target, optimize, true, lib_path);
    const exe = b.addExecutable(.{
        .name = "tmb-demo",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    if (zstd_lib_path.len > 0) run_exe.setEnvironmentVariable("LD_LIBRARY_PATH", zstd_lib_path);
    const run_step = b.step("run", "Run the demo");
    run_step.dependOn(&run_exe.step);

    // Tests
    const test_step = b.step("test", "Run unit tests");

    const test_files = [_]struct { name: []const u8, path: []const u8, link_zstd: bool }{
        .{ .name = "tmb", .path = "src/tmb.zig", .link_zstd = true },
        .{ .name = "roaring", .path = "src/roaring.zig", .link_zstd = false },
        .{ .name = "index", .path = "src/index.zig", .link_zstd = false },
        .{ .name = "codec", .path = "src/codec.zig", .link_zstd = false },
        .{ .name = "crc32c", .path = "src/crc32c.zig", .link_zstd = false },
        .{ .name = "model", .path = "src/model.zig", .link_zstd = false },
        .{ .name = "format", .path = "src/format.zig", .link_zstd = true },
        .{ .name = "vm_decimal", .path = "src/vm_decimal.zig", .link_zstd = true },
        .{ .name = "store", .path = "src/store.zig", .link_zstd = true },
    };

    inline for (test_files) |tf| {
        const mod = createModule(b, tf.path, target, optimize, tf.link_zstd, lib_path);
        const t = b.addTest(.{
            .name = tf.name,
            .root_module = mod,
        });
        const run_t = b.addRunArtifact(t);
        if (tf.link_zstd) {
            if (zstd_lib_path.len > 0) run_t.setEnvironmentVariable("LD_LIBRARY_PATH", zstd_lib_path);
        }
        test_step.dependOn(&run_t.step);
    }
}
