const std = @import("std");
const codec = @import("codec.zig");
const format = @import("format.zig");

const POW10: [7]f64 = .{ 1.0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6 };

const TS_MODE_DOD_DICT: u8 = 0;
const TS_MODE_DELTA_VARINT: u8 = 1;

const VAL_MODE_CONST: u8 = 0;
const VAL_MODE_DELTA_CONST: u8 = 1;
const VAL_MODE_DELTA: u8 = 2;
const VAL_MODE_DELTA2: u8 = 3;
const VAL_MODE_GORILLA_XOR: u8 = 4;

const MAX_EXACT_INT: f64 = @floatFromInt(@as(u64, 1) << 53);

fn decodeScaled(n: i64, e: u8) f64 {
    return @as(f64, @floatFromInt(n)) / POW10[e];
}

fn deltas(allocator: std.mem.Allocator, vals: []const i64) !?[]i64 {
    if (vals.len < 2) return null;
    var out = try allocator.alloc(i64, vals.len - 1);
    errdefer allocator.free(out);
    for (vals[0 .. vals.len - 1], vals[1..], 0..) |a, b, i| {
        const d = @as(i128, b) - @as(i128, a);
        out[i] = std.math.cast(i64, d) orelse {
            allocator.free(out);
            return null;
        };
    }
    return out;
}

const ScaleResult = struct {
    e: u8,
    ints: []i64,
    const_delta: ?i64, // Pre-computed during scale detection (avoids separate pass)
};

fn tryScaleToI64(allocator: std.mem.Allocator, values: []const f64) !?ScaleResult {
    const neg_zero_bits: u64 = @bitCast(@as(f64, -0.0));

    var stack_buf: [4096]i64 = undefined;
    const ints_buf = if (values.len <= 4096) stack_buf[0..values.len] else try allocator.alloc(i64, values.len);
    defer if (values.len > 4096) allocator.free(ints_buf);

    for (0..7) |e_usize| {
        const e: u8 = @intCast(e_usize);
        const scale = POW10[e];
        var valid = true;
        var first_delta: i64 = 0;
        var is_const_delta = true;

        for (values, 0..) |v, i| {
            if (e == 0 and (!std.math.isFinite(v) or @as(u64, @bitCast(v)) == neg_zero_bits)) {
                return null;
            }
            const scaled = @round(v * scale);
            if (@abs(scaled) > MAX_EXACT_INT) {
                valid = false;
                break;
            }
            const n: i64 = @intFromFloat(scaled);
            if (@as(u64, @bitCast(decodeScaled(n, e))) != @as(u64, @bitCast(v))) {
                valid = false;
                break;
            }
            ints_buf[i] = n;

            // Track const delta inline — avoids a separate full pass later
            if (i == 1) {
                first_delta = n - ints_buf[0];
            } else if (i > 1 and is_const_delta) {
                if (n - ints_buf[i - 1] != first_delta) is_const_delta = false;
            }
        }
        if (valid) {
            const result_ints = try allocator.dupe(i64, ints_buf);
            return .{
                .e = e,
                .ints = result_ints,
                .const_delta = if (is_const_delta and values.len >= 2) first_delta else null,
            };
        }
    }
    return null;
}

/// Encode timestamps as first-order zigzag varint deltas.
/// Simple fallback for irregular/random data where dictionary encoding
/// doesn't apply. Format: [first_ts: i64][delta[1]: varint][delta[2]: varint]...
fn encodeTsSubVarint(allocator: std.mem.Allocator, ts: []const i64) ![]u8 {
    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();

    var tmp: [8]u8 = undefined;
    std.mem.writeInt(i64, &tmp, ts[0], .little);
    try buf.appendSlice(&tmp);

    for (ts[0 .. ts.len - 1], ts[1..]) |a, b| {
        const delta = std.math.cast(i64, @as(i128, b) - @as(i128, a)) orelse return error.TimestampOverflow;
        try codec.putVarint64(&buf, codec.zigzag64(delta));
    }

    return buf.toOwnedSlice();
}

/// Try to encode timestamps using dictionary-encoded second-order deltas.
/// When there are few distinct DoD values (e.g., periodic jitter patterns),
/// this is far more compact than per-value encoding.
/// Returns null if there are too many distinct values (caller falls back to varint).
/// Uses a small linear array instead of a hash map — faster for <=16 entries.
/// Handles the constant-delta case (num_distinct==1, all DoD=0) with 0 index bits.
fn encodeTsSubDict(allocator: std.mem.Allocator, ts: []const i64) !?[]u8 {
    if (ts.len < 3) return null;

    // Collect distinct DoD values using a small linear array (max 16 entries).
    // Linear search is faster than a hash map for this tiny size.
    var dod_values: [16]i128 = undefined;
    var num_distinct: usize = 0;

    var prev_delta: i128 = @as(i128, ts[1]) - @as(i128, ts[0]);
    var prev_ts: i64 = ts[1];

    // First pass: collect distinct DoD values
    for (ts[2..]) |t| {
        const delta: i128 = @as(i128, t) - @as(i128, prev_ts);
        const dod: i128 = delta - prev_delta;

        var found = false;
        for (dod_values[0..num_distinct]) |v| {
            if (v == dod) {
                found = true;
                break;
            }
        }
        if (!found) {
            if (num_distinct >= 16) return null; // Too many distinct values
            dod_values[num_distinct] = dod;
            num_distinct += 1;
        }
        prev_delta = delta;
        prev_ts = t;
    }

    if (num_distinct == 0) return null;

    const bits_per_idx: u8 = if (num_distinct <= 1) 0 else if (num_distinct <= 2) 1 else if (num_distinct <= 4) 2 else if (num_distinct <= 8) 3 else 4;

    // Build output: [t0: i64][t1: i64][num_distinct: u8][dod_values: zigzag_varint[]][indices: bit-packed]
    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();

    var tmp: [8]u8 = undefined;
    std.mem.writeInt(i64, &tmp, ts[0], .little);
    try buf.appendSlice(&tmp);
    std.mem.writeInt(i64, &tmp, ts[1], .little);
    try buf.appendSlice(&tmp);
    try buf.append(@intCast(num_distinct));

    // Write distinct DoD values as zigzag varints
    for (dod_values[0..num_distinct]) |dod| {
        const clamped = std.math.cast(i64, dod) orelse return null;
        try codec.putVarint64(&buf, codec.zigzag64(clamped));
    }

    // Write bit-packed indices
    var bit_buf = codec.BitWriter.init(allocator);
    defer bit_buf.deinit();

    prev_delta = @as(i128, ts[1]) - @as(i128, ts[0]);
    prev_ts = ts[1];
    for (ts[2..]) |t| {
        const delta: i128 = @as(i128, t) - @as(i128, prev_ts);
        const dod: i128 = delta - prev_delta;

        // Linear search for the index
        var idx: u8 = 0;
        for (dod_values[0..num_distinct], 0..) |v, i| {
            if (v == dod) {
                idx = @intCast(i);
                break;
            }
        }
        try bit_buf.writeBits(@as(u64, idx), @as(u32, bits_per_idx));
        prev_delta = delta;
        prev_ts = t;
    }

    const index_bytes = try bit_buf.finish(allocator);
    defer allocator.free(index_bytes);
    try buf.appendSlice(index_bytes);

    return try buf.toOwnedSlice();
}

fn encodeTsSub(allocator: std.mem.Allocator, ts: []const i64) !struct { mode: u8, body: []u8 } {
    // Try dictionary-encoded DoD first — covers regular, patterned, and
    // constant-delta data (num_distinct==1 handles the constant case with 0 index bits).
    if (try encodeTsSubDict(allocator, ts)) |dict_body| {
        return .{ .mode = TS_MODE_DOD_DICT, .body = dict_body };
    }
    // Fall back to simple varint deltas for irregular/random data.
    return .{ .mode = TS_MODE_DELTA_VARINT, .body = try encodeTsSubVarint(allocator, ts) };
}

fn encodeValSub(allocator: std.mem.Allocator, vals: []const f64) !struct { mode: u8, body: []u8 } {
    const bits: u64 = @bitCast(vals[0]);
    var all_const = true;
    for (vals) |v| {
        if (@as(u64, @bitCast(v)) != bits) {
            all_const = false;
            break;
        }
    }
    if (all_const) {
        const body = try allocator.alloc(u8, 8);
        std.mem.writeInt(u64, body[0..8], bits, .little);
        return .{ .mode = VAL_MODE_CONST, .body = body };
    }

    const scaled = try tryScaleToI64(allocator, vals) orelse {
        return .{ .mode = VAL_MODE_GORILLA_XOR, .body = try codec.encodeValues(allocator, vals) };
    };
    defer allocator.free(scaled.ints);
    const e = scaled.e;
    const ints = scaled.ints;

    // Build head: [scale_byte][first_int_as_i64_le]
    var head = std.array_list.Managed(u8).init(allocator);
    defer head.deinit();
    try head.append(e);
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(i64, &tmp, ints[0], .little);
    try head.appendSlice(&tmp);

    // Use pre-computed const_delta from tryScaleToI64 (avoids separate full pass)
    if (scaled.const_delta) |d| {
        var body = std.array_list.Managed(u8).init(allocator);
        errdefer body.deinit();
        try body.appendSlice(head.items);
        try codec.putVarint64(&body, codec.zigzag64(d));
        return .{ .mode = VAL_MODE_DELTA_CONST, .body = try body.toOwnedSlice() };
    }

    const d1 = (try deltas(allocator, ints)) orelse {
        return .{ .mode = VAL_MODE_GORILLA_XOR, .body = try codec.encodeValues(allocator, vals) };
    };
    defer allocator.free(d1);

    // First-order deltas
    var first_order = std.array_list.Managed(u8).init(allocator);
    defer first_order.deinit();
    try first_order.appendSlice(head.items);
    for (d1) |d| {
        try codec.putVarint64(&first_order, codec.zigzag64(d));
    }

    // Second-order deltas
    var second_order = std.array_list.Managed(u8).init(allocator);
    defer second_order.deinit();
    try second_order.appendSlice(head.items);
    try codec.putVarint64(&second_order, codec.zigzag64(d1[0]));
    const d2 = (try deltas(allocator, d1)) orelse &[_]i64{};
    defer if (d2.len > 0) allocator.free(d2);
    for (d2) |d| {
        try codec.putVarint64(&second_order, codec.zigzag64(d));
    }

    if (second_order.items.len < first_order.items.len) {
        return .{ .mode = VAL_MODE_DELTA2, .body = try second_order.toOwnedSlice() };
    }
    return .{ .mode = VAL_MODE_DELTA, .body = try first_order.toOwnedSlice() };
}

pub const UnivariateCandidate = struct {
    codec: u8,
    raw: []u8,
};

/// Candidate univariate chunk encodings as `(codec, raw payload)`; the writer keeps the smaller.
/// Currently only produces VM decimal — the Gorilla codec (0x11) is decode-only for backward compat.
pub fn encodeUnivariateCandidates(allocator: std.mem.Allocator, ts: []const i64, vals: []const f64) ![]UnivariateCandidate {
    const ts_sub = try encodeTsSub(allocator, ts);
    defer allocator.free(ts_sub.body);
    const val_sub = try encodeValSub(allocator, vals);
    defer allocator.free(val_sub.body);

    var out = std.array_list.Managed(UnivariateCandidate).init(allocator);
    errdefer {
        for (out.items) |c| allocator.free(c.raw);
        out.deinit();
    }

    // VM decimal candidate — the only encoding we produce.
    var decimal = std.array_list.Managed(u8).init(allocator);
    errdefer decimal.deinit();
    try decimal.append(ts_sub.mode);
    try decimal.appendSlice(ts_sub.body);
    try decimal.append(val_sub.mode);
    try decimal.appendSlice(val_sub.body);
    try out.append(.{ .codec = format.CODEC_VM_DECIMAL, .raw = try decimal.toOwnedSlice() });

    return out.toOwnedSlice();
}

pub fn freeCandidates(allocator: std.mem.Allocator, candidates: []UnivariateCandidate) void {
    for (candidates) |c| allocator.free(c.raw);
    allocator.free(candidates);
}

fn takeSlice(data: []const u8, pos: *usize, n: usize) ![]const u8 {
    const end = pos.* + n;
    if (end > data.len) return error.TruncatedChunk;
    const s = data[pos.*..end];
    pos.* = end;
    return s;
}

fn readLeI64(data: []const u8, pos: *usize) !i64 {
    return std.mem.readInt(i64, (try takeSlice(data, pos, 8))[0..8], .little);
}

fn checkedAdd(a: i64, b: i64) !i64 {
    return std.math.add(i64, a, b) catch return error.DecimalChunkOverflow;
}

pub const DecodedUnivariate = struct {
    ts: []i64,
    vals: []f64,
};

/// Inverse of the CODEC_VM_DECIMAL payload.
pub fn decodeVmDecimal(allocator: std.mem.Allocator, data: []const u8, n: usize) !DecodedUnivariate {
    var pos: usize = 0;
    var ts = try std.array_list.Managed(i64).initCapacity(allocator, n);
    errdefer ts.deinit();
    var vals = try std.array_list.Managed(f64).initCapacity(allocator, n);
    errdefer vals.deinit();

    // Timestamp sub-stream
    const ts_mode = (try takeSlice(data, &pos, 1))[0];
    switch (ts_mode) {
        TS_MODE_DELTA_VARINT => {
            const first = try readLeI64(data, &pos);
            try ts.append(first);
            var prev = first;
            for (1..n) |_| {
                const zigzag = try codec.getVarint64(data, &pos);
                const delta = codec.unzigzag64(zigzag);
                const next = std.math.cast(i64, @as(i128, prev) + @as(i128, delta)) orelse return error.DecimalChunkOverflow;
                try ts.append(next);
                prev = next;
            }
        },
        TS_MODE_DOD_DICT => {
            if (n < 2) return error.BadDecimalChunk;
            const t0 = try readLeI64(data, &pos);
            const t1 = try readLeI64(data, &pos);
            const num_distinct = (try takeSlice(data, &pos, 1))[0];
            if (num_distinct == 0 or num_distinct > 16) return error.BadDecimalChunk;

            // Read distinct DoD values
            var dod_values = try allocator.alloc(i128, num_distinct);
            defer allocator.free(dod_values);
            for (0..num_distinct) |i| {
                const zigzag = try codec.getVarint64(data, &pos);
                dod_values[i] = @as(i128, codec.unzigzag64(zigzag));
            }

            const bits_per_idx: u8 = if (num_distinct <= 1) 0 else if (num_distinct <= 2) 1 else if (num_distinct <= 4) 2 else if (num_distinct <= 8) 3 else 4;

            // Read bit-packed indices and reconstruct timestamps
            const num_indices = n - 2;
            const index_bytes_len = (num_indices * bits_per_idx + 7) / 8;
            const index_data = try takeSlice(data, &pos, index_bytes_len);

            var reader = codec.BitReader.init(index_data);
            try ts.append(t0);
            try ts.append(t1);

            var prev_delta: i128 = @as(i128, t1) - @as(i128, t0);
            var prev_ts: i64 = t1;
            for (0..num_indices) |_| {
                const idx = try reader.readBits(@as(u32, bits_per_idx));
                if (idx >= num_distinct) return error.BadDecimalChunk;
                const dod = dod_values[@intCast(idx)];
                const delta = prev_delta + dod;
                const new_ts = @as(i128, prev_ts) + delta;
                const cast_ts = std.math.cast(i64, new_ts) orelse return error.DecimalChunkOverflow;
                try ts.append(cast_ts);
                prev_delta = delta;
                prev_ts = cast_ts;
            }
        },
        else => return error.BadDecimalChunkTimestampMode,
    }

    // Value sub-stream
    const val_mode = (try takeSlice(data, &pos, 1))[0];
    switch (val_mode) {
        VAL_MODE_CONST => {
            const bits = std.mem.readInt(u64, (try takeSlice(data, &pos, 8))[0..8], .little);
            const v: f64 = @bitCast(bits);
            for (0..n) |_| try vals.append(v);
        },
        VAL_MODE_DELTA_CONST, VAL_MODE_DELTA, VAL_MODE_DELTA2 => {
            const e = (try takeSlice(data, &pos, 1))[0];
            if (e >= POW10.len) return error.BadDecimalScale;
            var ints = try std.array_list.Managed(i64).initCapacity(allocator, n);
            defer ints.deinit();
            try ints.append(try readLeI64(data, &pos));
            switch (val_mode) {
                VAL_MODE_DELTA_CONST => {
                    const d = codec.unzigzag64(try codec.getVarint64(data, &pos));
                    for (1..n) |i| {
                        try ints.append(try checkedAdd(ints.items[i - 1], d));
                    }
                },
                VAL_MODE_DELTA => {
                    for (1..n) |i| {
                        const d = codec.unzigzag64(try codec.getVarint64(data, &pos));
                        try ints.append(try checkedAdd(ints.items[i - 1], d));
                    }
                },
                VAL_MODE_DELTA2 => {
                    var d = codec.unzigzag64(try codec.getVarint64(data, &pos));
                    for (1..n) |i| {
                        try ints.append(try checkedAdd(ints.items[i - 1], d));
                        if (i + 1 < n) {
                            d = try checkedAdd(d, codec.unzigzag64(try codec.getVarint64(data, &pos)));
                        }
                    }
                },
                else => unreachable,
            }
            for (ints.items) |x| {
                try vals.append(decodeScaled(x, e));
            }
        },
        VAL_MODE_GORILLA_XOR => {
            const decoded = try codec.decodeValues(allocator, data[pos..], n);
            defer allocator.free(decoded);
            try vals.appendSlice(decoded);
            pos = data.len;
        },
        else => return error.BadDecimalChunkValueMode,
    }

    if (pos != data.len) return error.TrailingBytesInDecimalChunk;

    return .{ .ts = try ts.toOwnedSlice(), .vals = try vals.toOwnedSlice() };
}

/// Decode a univariate chunk (either CODEC_GORILLA or CODEC_VM_DECIMAL).
pub fn decodeUnivariate(allocator: std.mem.Allocator, codec_id: u8, raw: []const u8, n: usize) !DecodedUnivariate {
    if (codec_id == format.CODEC_VM_DECIMAL) {
        return decodeVmDecimal(allocator, raw, n);
    }
    // CODEC_GORILLA: [ts_len: u32][GorillaDoD(ts)][GorillaXor(vals)]
    if (raw.len < 4) return error.TruncatedChunk;
    const ts_len = std.mem.readInt(u32, raw[0..4], .little);
    if (4 + ts_len > raw.len) return error.TruncatedChunk;
    const ts = try codec.decodeTimestamps(allocator, raw[4 .. 4 + ts_len], n);
    errdefer allocator.free(ts);
    const vals = try codec.decodeValues(allocator, raw[4 + ts_len ..], n);
    return .{ .ts = ts, .vals = vals };
}

// ---- Tests ----

test "vm decimal const values" {
    const allocator = std.testing.allocator;
    const ts = [_]i64{ 1000, 1000, 1000, 1000 };
    const vals = [_]f64{ 0.1, 0.1, 0.1, 0.1 };
    const candidates = try encodeUnivariateCandidates(allocator, &ts, &vals);
    defer freeCandidates(allocator, candidates);

    try std.testing.expect(candidates.len >= 1);
    try std.testing.expectEqual(format.CODEC_VM_DECIMAL, candidates[0].codec);

    const decoded = try decodeUnivariate(allocator, candidates[0].codec, candidates[0].raw, ts.len);
    defer allocator.free(decoded.ts);
    defer allocator.free(decoded.vals);
    try std.testing.expectEqualSlices(i64, &ts, decoded.ts);
    for (vals, decoded.vals) |a, b| {
        try std.testing.expectEqual(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
    }
}

test "vm decimal delta const" {
    const allocator = std.testing.allocator;
    var ts: [256]i64 = undefined;
    var vals: [256]f64 = undefined;
    for (0..256) |i| {
        ts[i] = 1_700_000_000_000_000_000 + @as(i64, @intCast(i)) * 15_000_000_000;
        vals[i] = 1_000_000.0 + @as(f64, @floatFromInt(i));
    }
    const candidates = try encodeUnivariateCandidates(allocator, &ts, &vals);
    defer freeCandidates(allocator, candidates);

    const decoded = try decodeUnivariate(allocator, candidates[0].codec, candidates[0].raw, ts.len);
    defer allocator.free(decoded.ts);
    defer allocator.free(decoded.vals);
    try std.testing.expectEqualSlices(i64, &ts, decoded.ts);
    for (vals, decoded.vals) |a, b| {
        try std.testing.expectEqual(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
    }
}

test "gorilla fallback for nan" {
    const allocator = std.testing.allocator;
    const ts = [_]i64{ 1000, 2000, 3000 };
    const vals = [_]f64{ std.math.nan(f64), 1.0, -0.0 };
    const candidates = try encodeUnivariateCandidates(allocator, &ts, &vals);
    defer freeCandidates(allocator, candidates);

    // Find and test each candidate
    for (candidates) |c| {
        const decoded = try decodeUnivariate(allocator, c.codec, c.raw, ts.len);
        defer allocator.free(decoded.ts);
        defer allocator.free(decoded.vals);
        try std.testing.expectEqualSlices(i64, &ts, decoded.ts);
        for (vals, decoded.vals) |a, b| {
            try std.testing.expectEqual(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
        }
    }
}
