const std = @import("std");

pub const BitWriter = struct {
    buf: []u8,
    len: usize,
    capacity: usize,
    acc: u128,
    acc_len: u32,
    allocator: ?std.mem.Allocator, // null when using stack buffer

    pub fn init(allocator: std.mem.Allocator) BitWriter {
        return initCapacity(allocator, 4096);
    }

    pub fn initCapacity(allocator: std.mem.Allocator, capacity: usize) BitWriter {
        const buf = allocator.alloc(u8, capacity) catch unreachable;
        return .{
            .buf = buf,
            .len = 0,
            .capacity = capacity,
            .acc = 0,
            .acc_len = 0,
            .allocator = allocator,
        };
    }

    /// Create a BitWriter from a caller-provided buffer (stack allocation, no heap).
    pub fn initFromSlice(buf: []u8) BitWriter {
        return .{
            .buf = buf,
            .len = 0,
            .capacity = buf.len,
            .acc = 0,
            .acc_len = 0,
            .allocator = null,
        };
    }

    pub fn deinit(self: *BitWriter) void {
        if (self.allocator) |a| a.free(self.buf);
    }

    /// Write the low `n` (<= 64) bits of `v`, most significant first.
    pub fn writeBits(self: *BitWriter, v: u64, n: u32) !void {
        std.debug.assert(n <= 64);
        if (n == 0) return;
        const masked = if (n == 64) v else v & ((@as(u64, 1) << @intCast(n)) - 1);
        self.acc = (self.acc << @intCast(n)) | @as(u128, masked);
        self.acc_len += n;
        while (self.acc_len >= 8) {
            self.acc_len -= 8;
            if (self.len >= self.capacity) {
                if (self.allocator) |a| {
                    self.capacity *= 2;
                    self.buf = try a.realloc(self.buf, self.capacity);
                } else {
                    return error.BitWriterOverflow;
                }
            }
            self.buf[self.len] = @truncate(self.acc >> @intCast(self.acc_len));
            self.len += 1;
        }
        self.acc &= (@as(u128, 1) << @intCast(self.acc_len)) - 1;
    }

    pub fn writeBit(self: *BitWriter, b: bool) !void {
        try self.writeBits(@intFromBool(b), 1);
    }

    pub fn finish(self: *BitWriter, allocator: std.mem.Allocator) ![]u8 {
        if (self.acc_len > 0) {
            if (self.len >= self.capacity) {
                if (self.allocator) |a| {
                    self.capacity *= 2;
                    self.buf = try a.realloc(self.buf, self.capacity);
                } else {
                    return error.BitWriterOverflow;
                }
            }
            self.buf[self.len] = @truncate(self.acc << @intCast(8 - self.acc_len));
            self.len += 1;
        }
        return allocator.dupe(u8, self.buf[0..self.len]);
    }
};

pub const BitReader = struct {
    data: []const u8,
    pos: usize,

    pub fn init(data: []const u8) BitReader {
        return .{ .data = data, .pos = 0 };
    }

    pub fn readBits(self: *BitReader, n: u32) !u64 {
        var v: u64 = 0;
        var left = n;
        while (left > 0) {
            if (self.pos / 8 >= self.data.len) return error.TruncatedBitstream;
            const byte = self.data[self.pos / 8];
            const avail: u32 = 8 - @as(u32, @intCast(self.pos % 8));
            const take = @min(avail, left);
            const bits = (@as(u64, byte) >> @intCast(avail - take)) & ((@as(u64, 1) << @intCast(take)) - 1);
            v = (v << @intCast(take)) | bits;
            self.pos += take;
            left -= take;
        }
        return v;
    }

    pub fn readBit(self: *BitReader) !bool {
        return (try self.readBits(1)) == 1;
    }
};

fn signExtend(v: u64, bits: u32) i128 {
    const shift: u6 = @intCast(64 - bits);
    return (@as(i128, @as(i64, @bitCast(v << shift))) >> shift);
}

/// Nanosecond-aware delta-of-delta timestamp encoding (GorillaDoD).
/// Uses stack buffer for small inputs to avoid heap allocation per call.
pub fn encodeTimestamps(allocator: std.mem.Allocator, ts: []const i64) ![]u8 {
    // Stack buffer for typical chunks (<= 512 samples = ~4.6KB worst case)
    // GorillaDoD worst case: 68 bits/sample = 8.5 bytes/sample
    var stack_buf: [8192]u8 = undefined;
    const use_stack = ts.len <= 960; // 960 * 8.5 = 8160 bytes < 8192
    var w = if (use_stack)
        BitWriter.initFromSlice(&stack_buf)
    else
        BitWriter.init(allocator);
    defer if (!use_stack) w.deinit();

    if (ts.len == 0) return w.finish(allocator);

    try w.writeBits(@bitCast(ts[0]), 64);
    if (ts.len < 2) return w.finish(allocator);

    try w.writeBits(@bitCast(ts[1]), 64);
    var prev_delta: i128 = @as(i128, ts[1]) - @as(i128, ts[0]);
    var prev_ts: i64 = ts[1];

    for (ts[2..]) |t| {
        const delta: i128 = @as(i128, t) - @as(i128, prev_ts);
        const dod: i128 = delta - prev_delta;
        if (dod == 0) {
            try w.writeBits(0b0, 1);
        } else if (dod >= -128 and dod <= 127) {
            try w.writeBits(0b10, 2);
            try w.writeBits(@as(u64, @bitCast(@as(i64, @as(i8, @intCast(dod))))), 8);
        } else if (dod >= -2_097_152 and dod <= 2_097_151) {
            try w.writeBits(0b110, 3);
            try w.writeBits(@bitCast(@as(i64, @intCast(dod))), 22);
        } else if (dod >= -8_589_934_592 and dod <= 8_589_934_591) {
            try w.writeBits(0b1110, 4);
            try w.writeBits(@bitCast(@as(i64, @intCast(dod))), 34);
        } else {
            try w.writeBits(0b1111, 4);
            try w.writeBits(@bitCast(t), 64);
        }
        prev_delta = delta;
        prev_ts = t;
    }
    return w.finish(allocator);
}

pub fn decodeTimestamps(allocator: std.mem.Allocator, data: []const u8, n: usize) ![]i64 {
    var out = try std.array_list.Managed(i64).initCapacity(allocator, n);
    errdefer out.deinit();
    if (n == 0) return out.toOwnedSlice();

    var r = BitReader.init(data);
    const t0: i64 = @bitCast(try r.readBits(64));
    try out.append(t0);
    if (n == 1) return out.toOwnedSlice();

    const t1: i64 = @bitCast(try r.readBits(64));
    try out.append(t1);
    var prev_delta: i128 = @as(i128, t1) - @as(i128, t0);
    var prev_ts: i64 = t1;

    for (2..n) |_| {
        const t: i64 = if (!try r.readBit())
            @intCast(@as(i128, prev_ts) + prev_delta)
        else if (!try r.readBit())
            @intCast(@as(i128, prev_ts) + prev_delta + signExtend(try r.readBits(8), 8))
        else if (!try r.readBit())
            @intCast(@as(i128, prev_ts) + prev_delta + signExtend(try r.readBits(22), 22))
        else if (!try r.readBit())
            @intCast(@as(i128, prev_ts) + prev_delta + signExtend(try r.readBits(34), 34))
        else
            @bitCast(try r.readBits(64));
        prev_delta = @as(i128, t) - @as(i128, prev_ts);
        prev_ts = t;
        try out.append(t);
    }
    return out.toOwnedSlice();
}

/// Gorilla XOR value encoding on raw IEEE-754 bits (lossless for NaN, -0.0, ±inf).
/// Uses stack buffer for small inputs to avoid heap allocation per call.
pub fn encodeValues(allocator: std.mem.Allocator, values: []const f64) ![]u8 {
    var stack_buf: [8192]u8 = undefined;
    const use_stack = values.len <= 512;
    var w = if (use_stack)
        BitWriter.initFromSlice(&stack_buf)
    else
        BitWriter.init(allocator);
    defer if (!use_stack) w.deinit();
    if (values.len == 0) return w.finish(allocator);

    var prev_val: u64 = @bitCast(values[0]);
    try w.writeBits(prev_val, 64);
    var prev_leading: u8 = 0xFF;
    var prev_trailing: u8 = 0;

    for (values[1..]) |v| {
        const bits: u64 = @bitCast(v);
        const xor = bits ^ prev_val;
        if (xor == 0) {
            try w.writeBit(false);
        } else {
            try w.writeBit(true);
            const leading: u8 = @min(@as(u8, @intCast(@clz(xor))), 31);
            const trailing: u8 = @intCast(@ctz(xor));
            if (prev_leading != 0xFF and leading >= prev_leading and trailing >= prev_trailing) {
                try w.writeBit(false);
                const sig: u32 = 64 - @as(u32, prev_leading) - @as(u32, prev_trailing);
                try w.writeBits(xor >> @intCast(prev_trailing), sig);
            } else {
                try w.writeBit(true);
                try w.writeBits(leading, 5);
                const sig: u32 = 64 - @as(u32, leading) - @as(u32, trailing);
                try w.writeBits(@as(u64, sig) - 1, 6);
                try w.writeBits(xor >> @intCast(trailing), sig);
                prev_leading = leading;
                prev_trailing = trailing;
            }
        }
        prev_val = bits;
    }
    return w.finish(allocator);
}

pub fn decodeValues(allocator: std.mem.Allocator, data: []const u8, n: usize) ![]f64 {
    var out = try std.array_list.Managed(f64).initCapacity(allocator, n);
    errdefer out.deinit();
    if (n == 0) return out.toOwnedSlice();

    var r = BitReader.init(data);
    var prev = try r.readBits(64);
    try out.append(@bitCast(prev));
    var lead: u32 = 0;
    var trail: u32 = 0;

    for (1..n) |_| {
        if (try r.readBit()) {
            if (try r.readBit()) {
                lead = @intCast(try r.readBits(5));
                const sig: u32 = @as(u32, @intCast(try r.readBits(6))) + 1;
                if (lead + sig > 64) return error.XorWindowOverflow;
                trail = 64 - lead - sig;
            }
            const sig = 64 - lead - trail;
            prev ^= (try r.readBits(sig)) << @intCast(trail);
        }
        try out.append(@bitCast(prev));
    }
    return out.toOwnedSlice();
}

// ---- LEB128 varints ----

pub fn putVarint(buf: *std.array_list.Managed(u8), v: u32) !void {
    var val = v;
    while (val >= 0x80) {
        try buf.append(@as(u8, @truncate(val)) | 0x80);
        val >>= 7;
    }
    try buf.append(@truncate(val));
}

pub fn getVarint(buf: []const u8, pos: *usize) !u32 {
    var v: u64 = 0;
    var shift: u6 = 0;
    while (shift < 35) : (shift += 7) {
        if (pos.* >= buf.len) return error.VarintTruncated;
        const b = buf[pos.*];
        pos.* += 1;
        v |= @as(u64, b & 0x7F) << shift;
        if (b & 0x80 == 0) {
            return std.math.cast(u32, v) orelse return error.VarintOverflow;
        }
    }
    return error.VarintTooLong;
}

pub fn putVarint64(buf: *std.array_list.Managed(u8), v: u64) !void {
    var val = v;
    while (val >= 0x80) {
        try buf.append(@as(u8, @truncate(val)) | 0x80);
        val >>= 7;
    }
    try buf.append(@truncate(val));
}

pub fn getVarint64(buf: []const u8, pos: *usize) !u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (shift < 70) : (shift += 7) {
        if (pos.* >= buf.len) return error.VarintTruncated;
        const b = buf[pos.*];
        pos.* += 1;
        v |= @as(u64, b & 0x7F) << @intCast(shift);
        if (b & 0x80 == 0) return v;
    }
    return error.VarintTooLong;
}

pub fn zigzag64(v: i64) u64 {
    return @bitCast((v << 1) ^ (v >> 63));
}

pub fn unzigzag64(v: u64) i64 {
    return @as(i64, @intCast(v >> 1)) ^ -(@as(i64, @intCast(v & 1)));
}

pub fn zigzag32(v: i32) u64 {
    return @as(u64, @bitCast(@as(i64, (v << 1) ^ (v >> 31))));
}

pub fn unzigzag32(v: u64) !i32 {
    const u = unzigzag64(v);
    return std.math.cast(i32, u) orelse return error.ZigzagI32Overflow;
}

/// Zigzag-delta LEB128 stream: value 0 zigzagged, then per-element delta vs its predecessor.
pub fn putZigzagDelta(buf: *std.array_list.Managed(u8), vals: []const i64) !void {
    var prev: i64 = 0;
    for (vals) |v| {
        try putVarint64(buf, zigzag64(v -% prev));
        prev = v;
    }
}

pub fn getZigzagDelta(allocator: std.mem.Allocator, buf: []const u8, pos: *usize, n: usize) ![]i64 {
    var out = try std.array_list.Managed(i64).initCapacity(allocator, n);
    errdefer out.deinit();
    var prev: i64 = 0;
    for (0..n) |_| {
        const v = unzigzag64(try getVarint64(buf, pos));
        prev +%= v;
        try out.append(prev);
    }
    return out.toOwnedSlice();
}

pub fn putZigzagDeltaI32(buf: *std.array_list.Managed(u8), vals: []const i32) !void {
    var prev: i32 = 0;
    for (vals) |v| {
        try putVarint64(buf, zigzag32(v -% prev));
        prev = v;
    }
}

pub fn getZigzagDeltaI32(allocator: std.mem.Allocator, buf: []const u8, pos: *usize, n: usize) ![]i32 {
    var out = try std.array_list.Managed(i32).initCapacity(allocator, n);
    errdefer out.deinit();
    var prev: i32 = 0;
    for (0..n) |_| {
        const v = try unzigzag32(try getVarint64(buf, pos));
        prev +%= v;
        try out.append(prev);
    }
    return out.toOwnedSlice();
}

// ---- Tests ----

test "bitwriter msb first" {
    var w = BitWriter.init(std.testing.allocator);
    defer w.deinit();
    try w.writeBits(0b101, 3);
    try w.writeBits(std.math.maxInt(u64), 64);
    const b = try w.finish(std.testing.allocator);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(usize, 9), b.len);
    try std.testing.expectEqual(@as(u8, 0b1011_1111), b[0]);
    try std.testing.expectEqual(@as(u8, 0b1110_0000), b[8]);
}

test "dod round trip" {
    const allocator = std.testing.allocator;
    const ts = [_]i64{ 0, 10, 20, 31, 100, 100, 50 };
    const enc = try encodeTimestamps(allocator, &ts);
    defer allocator.free(enc);
    const dec = try decodeTimestamps(allocator, enc, ts.len);
    defer allocator.free(dec);
    try std.testing.expectEqualSlices(i64, &ts, dec);
}

test "dod extreme values" {
    const allocator = std.testing.allocator;
    const ts = [_]i64{ std.math.minInt(i64), std.math.maxInt(i64), std.math.minInt(i64), 0, -1 };
    const enc = try encodeTimestamps(allocator, &ts);
    defer allocator.free(enc);
    const dec = try decodeTimestamps(allocator, enc, ts.len);
    defer allocator.free(dec);
    try std.testing.expectEqualSlices(i64, &ts, dec);
}

test "xor round trip special values" {
    const allocator = std.testing.allocator;
    const vals = [_]f64{ 0.0, -0.0, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64), 1.0, 1.0, 1.5 };
    const enc = try encodeValues(allocator, &vals);
    defer allocator.free(enc);
    const dec = try decodeValues(allocator, enc, vals.len);
    defer allocator.free(dec);
    for (vals, dec) |a, b| {
        try std.testing.expectEqual(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
    }
}

test "varint round trip" {
    var buf = std.array_list.Managed(u8).init(std.testing.allocator);
    defer buf.deinit();
    const vals = [_]u32{ 0, 1, 127, 128, 16383, 16384, std.math.maxInt(u32) };
    for (vals) |v| try putVarint(&buf, v);
    var pos: usize = 0;
    for (vals) |v| {
        try std.testing.expectEqual(v, try getVarint(buf.items, &pos));
    }
    try std.testing.expectEqual(buf.items.len, pos);
}

test "zigzag delta round trip" {
    const allocator = std.testing.allocator;
    var buf = std.array_list.Managed(u8).init(allocator);
    defer buf.deinit();
    const vals = [_]i64{ 0, 1, -1, std.math.minInt(i64), std.math.maxInt(i64), 123, -123 };
    try putZigzagDelta(&buf, &vals);
    var pos: usize = 0;
    const dec = try getZigzagDelta(allocator, buf.items, &pos, vals.len);
    defer allocator.free(dec);
    try std.testing.expectEqualSlices(i64, &vals, dec);
}
