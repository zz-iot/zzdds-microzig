//! CYW43439 L2 multicast MAC filter encoder and MicroZig Wi-Fi hook
//! (docs/design/concurrency/mcu-adapter.md#pcb-budget-multicast-and-reconnect).
//!
//! Encodes active L2 multicast MACs into the `mcast_list` iovar payload format
//! expected by CYW43439 firmware:
//!   - 4-byte little-endian count (`u32`)
//!   - `count` packed 6-byte Ethernet MAC addresses (max 10 MACs in 64 bytes)

const std = @import("std");
const builtin = @import("builtin");

pub const MAX_CYW43_MCAST_MACS: usize = 10;
pub const MCAST_LIST_BUF_BYTES: usize = 4 + MAX_CYW43_MCAST_MACS * 6; // 64 B

/// Encode `macs` into a zero-padded 64-byte `mcast_list` iovar buffer.
pub fn encodeMcastList(macs: []const [6]u8, out: *[MCAST_LIST_BUF_BYTES]u8) ![]const u8 {
    if (macs.len > MAX_CYW43_MCAST_MACS) return error.TooManyMulticastMacs;
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], @intCast(macs.len), .little);
    for (macs, 0..) |mac, i| {
        @memcpy(out[4 + i * 6 ..][0..6], &mac);
    }
    return out[0..];
}

pub const Cyw43McastHook = if (builtin.os.tag == .freestanding) struct {
    const microzig = @import("microzig");
    const WifiChip = microzig.hal.drivers.WiFi.Chip;

    wifi: *WifiChip,

    pub fn init(wifi: *WifiChip) @This() {
        return .{ .wifi = wifi };
    }

    pub fn setMacFilter(ctx: *anyopaque, macs: []const [6]u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        var buf: [MCAST_LIST_BUF_BYTES]u8 = undefined;
        const payload = try encodeMcastList(macs, &buf);
        try self.wifi.wifi.set_var("mcast_list", payload);
    }
} else struct {};
