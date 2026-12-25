const std = @import("std");

extern "c" fn close(fd: c_int) c_int;

/// A byte range [start, end).
pub const Range = struct { start: u64, end: u64 };

/// Sort and merge ranges whose gap is <= `gap` while the merged size stays <= `max`.
/// Overlapping ranges are always merged; a single range is never split.
/// Direct port of Rust's `coalesce_ranges` in reader.rs.
pub fn coalesceRanges(allocator: std.mem.Allocator, ranges: []const Range, gap: u64, max: u64) ![]Range {
    if (ranges.len == 0) return allocator.alloc(Range, 0);

    const sorted = try allocator.dupe(Range, ranges);
    defer allocator.free(sorted);
    std.mem.sort(Range, sorted, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.end < b.end;
        }
    }.lessThan);

    var out = std.array_list.Managed(Range).init(allocator);
    errdefer out.deinit();

    for (sorted) |r| {
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            const end = @max(last.end, r.end);
            // Overlapping, or gap <= `gap` and merged size <= `max`
            if (r.start < last.end or (r.start <= last.end +| gap and end - last.start <= max)) {
                last.end = end;
                continue;
            }
        }
        try out.append(r);
    }

    return out.toOwnedSlice();
}

/// ByteStore is a pluggable byte-range read interface, equivalent to Rust's
/// `ObjectStore` trait. Implementations can be backed by memory, local files,
/// S3, or any other byte-addressable storage.
///
/// The interface is intentionally synchronous and minimal. Async backends
/// (e.g. via zio) can block internally or use a separate async reader path.
pub const ByteStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        getSize: *const fn (ptr: *anyopaque) anyerror!u64,
        getRange: *const fn (ptr: *anyopaque, offset: u64, buf: []u8) anyerror!void,
    };

    pub fn getSize(self: ByteStore) !u64 {
        return self.vtable.getSize(self.ptr);
    }

    /// Read exactly `buf.len` bytes starting at `offset` into `buf`.
    pub fn getRange(self: ByteStore, offset: u64, buf: []u8) !void {
        return self.vtable.getRange(self.ptr, offset, buf);
    }

    /// Read a range and return an owned slice.
    pub fn getRangeAlloc(self: ByteStore, allocator: std.mem.Allocator, offset: u64, len: usize) ![]u8 {
        const buf = try allocator.alloc(u8, len);
        errdefer allocator.free(buf);
        try self.getRange(offset, buf);
        return buf;
    }
};

/// MemoryStore wraps an in-memory byte slice as a ByteStore.
pub const MemoryStore = struct {
    data: []const u8,

    pub fn init(data: []const u8) MemoryStore {
        return .{ .data = data };
    }

    pub fn store(self: *MemoryStore) ByteStore {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn getSizeImpl(ptr: *anyopaque) anyerror!u64 {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        return self.data.len;
    }

    fn getRangeImpl(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const self: *MemoryStore = @ptrCast(@alignCast(ptr));
        if (offset + buf.len > self.data.len) return error.OutOfBounds;
        @memcpy(buf, self.data[offset..][0..buf.len]);
    }

    const vtable = ByteStore.VTable{
        .getSize = getSizeImpl,
        .getRange = getRangeImpl,
    };
};

/// FileStore reads from a local file using pread (positional reads).
/// Uses std.c primitives for maximum compatibility across Zig versions.
pub const FileStore = struct {
    fd: std.c.fd_t,
    size: u64,

    pub fn init(fd: std.c.fd_t) !FileStore {
        const size = std.c.lseek(fd, 0, std.c.SEEK.END);
        if (size < 0) return error.SeekFailed;
        _ = std.c.lseek(fd, 0, std.c.SEEK.SET);
        return .{
            .fd = fd,
            .size = @intCast(size),
        };
    }

    pub fn openPath(path: []const u8) !FileStore {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.NameTooLong;
        const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) return error.OpenFailed;
        return init(fd) catch |err| {
            _ = close(fd);
            return err;
        };
    }

    pub fn deinit(self: *FileStore) void {
        _ = close(self.fd);
    }

    pub fn store(self: *FileStore) ByteStore {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn getSizeImpl(ptr: *anyopaque) anyerror!u64 {
        const self: *FileStore = @ptrCast(@alignCast(ptr));
        return self.size;
    }

    fn getRangeImpl(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const self: *FileStore = @ptrCast(@alignCast(ptr));
        var total: usize = 0;
        while (total < buf.len) {
            const n = std.c.pread(self.fd, buf[total..].ptr, buf.len - total, @intCast(offset + total));
            if (n <= 0) return error.UnexpectedEndOfFile;
            total += @intCast(n);
        }
    }

    const vtable = ByteStore.VTable{
        .getSize = getSizeImpl,
        .getRange = getRangeImpl,
    };
};

/// CountingStore wraps any ByteStore and counts GET requests and bytes read.
/// Equivalent to Rust's CountingObjectStore — used to verify I/O efficiency.
pub const CountingStore = struct {
    inner: ByteStore,
    get_calls: u64 = 0,
    bytes_read: u64 = 0,

    pub fn init(inner: ByteStore) CountingStore {
        return .{ .inner = inner };
    }

    pub fn store(self: *CountingStore) ByteStore {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn snapshot(self: *const CountingStore) struct { gets: u64, bytes: u64 } {
        return .{ .gets = self.get_calls, .bytes = self.bytes_read };
    }

    pub fn reset(self: *CountingStore) void {
        self.get_calls = 0;
        self.bytes_read = 0;
    }

    fn getSizeImpl(ptr: *anyopaque) anyerror!u64 {
        const self: *CountingStore = @ptrCast(@alignCast(ptr));
        return self.inner.getSize();
    }

    fn getRangeImpl(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const self: *CountingStore = @ptrCast(@alignCast(ptr));
        self.get_calls += 1;
        self.bytes_read += buf.len;
        return self.inner.getRange(offset, buf);
    }

    const vtable = ByteStore.VTable{
        .getSize = getSizeImpl,
        .getRange = getRangeImpl,
    };
};

/// LatencyStore wraps any ByteStore and adds artificial latency per GET.
/// Simulates S3/network round-trip time for benchmarking.
pub const LatencyStore = struct {
    inner: ByteStore,
    latency_ns: u64,

    pub fn init(inner: ByteStore, latency_ns: u64) LatencyStore {
        return .{ .inner = inner, .latency_ns = latency_ns };
    }

    pub fn store(self: *LatencyStore) ByteStore {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn getSizeImpl(ptr: *anyopaque) anyerror!u64 {
        const self: *LatencyStore = @ptrCast(@alignCast(ptr));
        return self.inner.getSize();
    }

    fn getRangeImpl(ptr: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const self: *LatencyStore = @ptrCast(@alignCast(ptr));
        if (self.latency_ns > 0) {
            const ts = std.c.timespec{
                .sec = @intCast(self.latency_ns / std.time.ns_per_s),
                .nsec = @intCast(self.latency_ns % std.time.ns_per_s),
            };
            _ = std.c.nanosleep(&ts, null);
        }
        return self.inner.getRange(offset, buf);
    }

    const vtable = ByteStore.VTable{
        .getSize = getSizeImpl,
        .getRange = getRangeImpl,
    };
};

// --- Tests ---

test "MemoryStore getSize and getRange" {
    const data = "hello world";
    var ms = MemoryStore.init(data);
    const s = ms.store();

    try std.testing.expectEqual(@as(u64, 11), try s.getSize());

    var buf: [5]u8 = undefined;
    try s.getRange(0, &buf);
    try std.testing.expectEqualStrings("hello", &buf);

    try s.getRange(6, &buf);
    try std.testing.expectEqualStrings("world", &buf);
}

test "MemoryStore getRangeAlloc" {
    const data = "abcdef";
    var ms = MemoryStore.init(data);
    const s = ms.store();

    const slice = try s.getRangeAlloc(std.testing.allocator, 2, 3);
    defer std.testing.allocator.free(slice);
    try std.testing.expectEqualStrings("cde", slice);
}

test "MemoryStore out of bounds" {
    const data = "hi";
    var ms = MemoryStore.init(data);
    const s = ms.store();

    var buf: [5]u8 = undefined;
    try std.testing.expectError(error.OutOfBounds, s.getRange(0, &buf));
}

test "FileStore read" {
    const path = "/tmp/tmb_store_test.bin";
    defer _ = std.c.unlink(path);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch unreachable;

    // Write test data
    {
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        try std.testing.expect(fd >= 0);
        defer _ = close(fd);
        const data = "hello world";
        const n = std.c.write(fd, data.ptr, data.len);
        try std.testing.expectEqual(@as(isize, data.len), n);
    }

    var fs = try FileStore.openPath(path);
    defer fs.deinit();

    const s = fs.store();
    try std.testing.expectEqual(@as(u64, 11), try s.getSize());

    var buf: [5]u8 = undefined;
    try s.getRange(6, &buf);
    try std.testing.expectEqualStrings("world", &buf);
}

test "CountingStore counts gets and bytes" {
    const data = "hello world";
    var ms = MemoryStore.init(data);
    var cs = CountingStore.init(ms.store());
    const s = cs.store();

    var buf: [5]u8 = undefined;
    try s.getRange(0, &buf);
    try s.getRange(6, &buf);

    const snap = cs.snapshot();
    try std.testing.expectEqual(@as(u64, 2), snap.gets);
    try std.testing.expectEqual(@as(u64, 10), snap.bytes);

    cs.reset();
    const snap2 = cs.snapshot();
    try std.testing.expectEqual(@as(u64, 0), snap2.gets);
    try std.testing.expectEqual(@as(u64, 0), snap2.bytes);
}

test "coalesceRanges: non-overlapping far apart" {
    const ranges = [_]Range{
        .{ .start = 0, .end = 100 },
        .{ .start = 200000, .end = 200100 }, // gap = ~200KB > 64KB gap threshold
    };
    const merged = try coalesceRanges(std.testing.allocator, &ranges, 64 * 1024, 8 * 1024 * 1024);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
}

test "coalesceRanges: overlapping ranges merge" {
    const ranges = [_]Range{
        .{ .start = 0, .end = 100 },
        .{ .start = 50, .end = 200 },
    };
    const merged = try coalesceRanges(std.testing.allocator, &ranges, 64 * 1024, 8 * 1024 * 1024);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(u64, 0), merged[0].start);
    try std.testing.expectEqual(@as(u64, 200), merged[0].end);
}

test "coalesceRanges: nearby ranges merge within gap" {
    const ranges = [_]Range{
        .{ .start = 0, .end = 100 },
        .{ .start = 200, .end = 300 }, // gap = 100 bytes
    };
    const merged = try coalesceRanges(std.testing.allocator, &ranges, 64 * 1024, 8 * 1024 * 1024);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(u64, 0), merged[0].start);
    try std.testing.expectEqual(@as(u64, 300), merged[0].end);
}

test "coalesceRanges: max size prevents merge" {
    const ranges = [_]Range{
        .{ .start = 0, .end = 100 },
        .{ .start = 200, .end = 300 },
    };
    // gap=1000 allows merge, but max=150 prevents it (merged would be 300 bytes)
    const merged = try coalesceRanges(std.testing.allocator, &ranges, 1000, 150);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
}

test "coalesceRanges: many small ranges coalesce into few" {
    // Simulate 1000 chunks of 100 bytes each, contiguous
    var ranges: [1000]Range = undefined;
    for (0..1000) |i| {
        ranges[i] = .{ .start = @as(u64, @intCast(i * 100)), .end = @as(u64, @intCast(i * 100 + 100)) };
    }
    const merged = try coalesceRanges(std.testing.allocator, &ranges, 64 * 1024, 8 * 1024 * 1024);
    defer std.testing.allocator.free(merged);
    // All contiguous → should merge into 1 range
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(u64, 0), merged[0].start);
    try std.testing.expectEqual(@as(u64, 100000), merged[0].end);
}
