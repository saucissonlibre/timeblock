const std = @import("std");

const POLY: u32 = 0x82F63B78;

var table: [256]u32 = undefined;
var table_init = false;

fn initTable() void {
    if (table_init) return;
    for (0..256) |i| {
        var crc: u32 = @intCast(i);
        for (0..8) |_| {
            crc = if (crc & 1 != 0) (crc >> 1) ^ POLY else crc >> 1;
        }
        table[i] = crc;
    }
    table_init = true;
}

pub fn crc32c(data: []const u8) u32 {
    initTable();
    var crc: u32 = 0xFFFFFFFF;
    for (data) |b| {
        crc = table[(crc ^ b) & 0xFF] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFF;
}

test "crc32c known values" {
    // CRC32C of "123456789" = 0xE3069283
    try std.testing.expectEqual(@as(u32, 0xE3069283), crc32c("123456789"));
    try std.testing.expectEqual(@as(u32, 0), crc32c(""));
}
