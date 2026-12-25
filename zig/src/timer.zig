const std = @import("std");

/// Simple monotonic timer — replacement for std.time.Timer (removed in Zig 0.15+).
pub const Timer = struct {
    start_ns: i128,

    pub fn start() Timer {
        return .{ .start_ns = nowNs() };
    }

    pub fn read(self: *const Timer) u64 {
        return @intCast(nowNs() - self.start_ns);
    }

    pub fn reset(self: *Timer) void {
        self.start_ns = nowNs();
    }

    fn nowNs() i128 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
    }
};
