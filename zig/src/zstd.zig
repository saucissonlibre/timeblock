const std = @import("std");

// zstd C interop with reusable contexts (matching Rust's zstd::bulk::Compressor pattern)
const c = struct {
    pub extern fn ZSTD_compress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize, compressionLevel: c_int) usize;
    pub extern fn ZSTD_decompress(dst: [*]u8, dstCapacity: usize, src: [*]const u8, compressedSize: usize) usize;
    pub extern fn ZSTD_compressBound(srcSize: usize) usize;
    pub extern fn ZSTD_isError(code: usize) c_uint;
    pub extern fn ZSTD_getFrameContentSize(src: [*]const u8, srcSize: usize) c_ulonglong;
    pub extern fn ZSTD_getErrorName(code: usize) [*:0]const u8;

    // Context-based API (reusable, much faster for many small compressions)
    pub extern fn ZSTD_createCCtx() ?*anyopaque;
    pub extern fn ZSTD_freeCCtx(cctx: ?*anyopaque) usize;
    pub extern fn ZSTD_compress2(cctx: ?*anyopaque, dst: [*]u8, dstCapacity: usize, src: [*]const u8, srcSize: usize) usize;
    pub extern fn ZSTD_CCtx_setParameter(cctx: ?*anyopaque, param: c_int, value: c_int) usize;
    pub extern fn ZSTD_createDCtx() ?*anyopaque;
    pub extern fn ZSTD_freeDCtx(dctx: ?*anyopaque) usize;
    pub extern fn ZSTD_decompressDCtx(dctx: ?*anyopaque, dst: [*]u8, dstCapacity: usize, src: [*]const u8, compressedSize: usize) usize;
};

pub const ZSTD_CONTENTSIZE_UNKNOWN: c_ulonglong = @bitCast(@as(c_longlong, -1));
pub const ZSTD_CONTENTSIZE_ERROR: c_ulonglong = @bitCast(@as(c_longlong, -2));
const ZSTD_c_compressionLevel: c_int = 100;

/// Reusable zstd compressor. Create once, use for many compressions.
/// Matches Rust's zstd::bulk::Compressor pattern.
pub const Compressor = struct {
    cctx: *anyopaque,
    scratch: []u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, level: i32) !Compressor {
        const cctx = c.ZSTD_createCCtx() orelse return error.ZstdInitFailed;
        errdefer _ = c.ZSTD_freeCCtx(cctx);
        if (c.ZSTD_isError(c.ZSTD_CCtx_setParameter(cctx, ZSTD_c_compressionLevel, level)) != 0) {
            return error.ZstdParamFailed;
        }
        // Pre-allocate a scratch buffer for typical chunk sizes
        const scratch = try allocator.alloc(u8, 256 * 1024);
        return .{
            .cctx = cctx,
            .scratch = scratch,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Compressor) void {
        _ = c.ZSTD_freeCCtx(self.cctx);
        self.allocator.free(self.scratch);
    }

    /// Compress data, reusing the context and scratch buffer.
    /// Returns a slice valid until the next compress call.
    pub fn compress(self: *Compressor, data: []const u8) ![]const u8 {
        const bound = c.ZSTD_compressBound(data.len);
        if (bound > self.scratch.len) {
            self.allocator.free(self.scratch);
            self.scratch = try self.allocator.alloc(u8, bound);
        }
        const size = c.ZSTD_compress2(self.cctx, self.scratch.ptr, self.scratch.len, data.ptr, data.len);
        if (c.ZSTD_isError(size) != 0) return error.ZstdCompressionFailed;
        return self.scratch[0..size];
    }

    /// Compress data into a newly allocated buffer (caller owns).
    pub fn compressAlloc(self: *Compressor, allocator: std.mem.Allocator, data: []const u8) ![]u8 {
        const bound = c.ZSTD_compressBound(data.len);
        const buf = try allocator.alloc(u8, bound);
        errdefer allocator.free(buf);
        const size = c.ZSTD_compress2(self.cctx, buf.ptr, bound, data.ptr, data.len);
        if (c.ZSTD_isError(size) != 0) return error.ZstdCompressionFailed;
        return allocator.realloc(buf, size);
    }
};

/// Reusable zstd decompressor.
pub const Decompressor = struct {
    dctx: *anyopaque,

    pub fn init() !Decompressor {
        const dctx = c.ZSTD_createDCtx() orelse return error.ZstdInitFailed;
        return .{ .dctx = dctx };
    }

    pub fn deinit(self: *Decompressor) void {
        _ = c.ZSTD_freeDCtx(self.dctx);
    }

    pub fn decompress(self: *Decompressor, allocator: std.mem.Allocator, data: []const u8) ![]u8 {
        const content_size = c.ZSTD_getFrameContentSize(data.ptr, data.len);
        if (content_size == ZSTD_CONTENTSIZE_ERROR) return error.ZstdInvalidFrame;
        if (content_size == ZSTD_CONTENTSIZE_UNKNOWN) {
            var capacity: usize = 64 * 1024;
            while (capacity <= 256 * 1024 * 1024) : (capacity *= 2) {
                const buf = try allocator.alloc(u8, capacity);
                const size = c.ZSTD_decompressDCtx(self.dctx, buf.ptr, capacity, data.ptr, data.len);
                if (c.ZSTD_isError(size) != 0) {
                    allocator.free(buf);
                    continue;
                }
                return allocator.realloc(buf, size);
            }
            return error.ZstdDecompressionFailed;
        }
        const buf = try allocator.alloc(u8, @intCast(content_size));
        errdefer allocator.free(buf);
        const size = c.ZSTD_decompressDCtx(self.dctx, buf.ptr, buf.len, data.ptr, data.len);
        if (c.ZSTD_isError(size) != 0) return error.ZstdDecompressionFailed;
        return buf;
    }
};

// ---- Simple one-shot API (for compatibility) ----

pub fn compress(allocator: std.mem.Allocator, data: []const u8, level: i32) ![]u8 {
    const bound = c.ZSTD_compressBound(data.len);
    const buf = try allocator.alloc(u8, bound);
    errdefer allocator.free(buf);
    const size = c.ZSTD_compress(buf.ptr, bound, data.ptr, data.len, level);
    if (c.ZSTD_isError(size) != 0) return error.ZstdCompressionFailed;
    return allocator.realloc(buf, size);
}

pub fn decompress(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const content_size = c.ZSTD_getFrameContentSize(data.ptr, data.len);
    if (content_size == ZSTD_CONTENTSIZE_ERROR) return error.ZstdInvalidFrame;
    if (content_size == ZSTD_CONTENTSIZE_UNKNOWN) {
        var capacity: usize = 64 * 1024;
        while (capacity <= 256 * 1024 * 1024) : (capacity *= 2) {
            const buf = try allocator.alloc(u8, capacity);
            const size = c.ZSTD_decompress(buf.ptr, capacity, data.ptr, data.len);
            if (c.ZSTD_isError(size) != 0) {
                allocator.free(buf);
                continue;
            }
            return allocator.realloc(buf, size);
        }
        return error.ZstdDecompressionFailed;
    }
    const buf = try allocator.alloc(u8, @intCast(content_size));
    errdefer allocator.free(buf);
    const size = c.ZSTD_decompress(buf.ptr, buf.len, data.ptr, data.len);
    if (c.ZSTD_isError(size) != 0) return error.ZstdDecompressionFailed;
    return buf;
}
