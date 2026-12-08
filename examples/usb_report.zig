const std = @import("std");
const microzig = @import("microzig");
const usb = microzig.core.usb;
const time = microzig.hal.time;
const Device = microzig.hal.usb.Polled(.{});

var device: Device = undefined;
var controller: usb.DeviceController(.{
    .bcd_usb = Device.max_supported_bcd_usb,
    .device_triple = .unspecified,
    .vendor = Device.default_vendor_id,
    .product = Device.default_product_id,
    .bcd_device = .v1_00,
    .serial = if (@hasDecl(@import("root"), "usb_serial")) @import("root").usb_serial else "zzdds-pico2-participant",
    .max_supported_packet_size = Device.max_supported_packet_size,
    .configurations = &.{.{
        .attributes = .{ .self_powered = false },
        .max_current_ma = 50,
        .Drivers = struct {
            serial: usb.drivers.CDC,
        },
    }},
}, .{.{ .serial = .{
    .itf_notifi = "zzdds Pico Probe CDC",
    .itf_data = "zzdds Pico Probe CDC Data",
} }}) = .init;

pub fn init() void {
    device = .init();
}

pub fn report(result: ?anyerror, arena_high_water: usize) noreturn {
    var buffer: [128]u8 = undefined;
    const message = if (result) |err|
        std.fmt.bufPrint(&buffer, "zzdds FAIL {s} arena_high_water={d} B\r\n", .{ @errorName(err), arena_high_water })
    else
        std.fmt.bufPrint(&buffer, "zzdds PASS arena_high_water={d} B\r\n", .{arena_high_water});
    const line = message catch "zzdds result formatting failed\r\n";

    // Probe completion does not depend on a serial terminal. Repeat the
    // stored result so a terminal can attach at any time after boot.
    var next_report_us: u64 = 0;
    while (true) {
        poll();
        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= next_report_us) {
            if (controller.drivers()) |drivers| {
                write(&drivers.serial, line);
                next_report_us = now_us + std.time.us_per_s;
            }
        }
        time.sleep_ms(1);
    }
}

pub fn emit(comptime format: []const u8, args: anytype) void {
    if (controller.drivers()) |drivers| {
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, format ++ "\r\n", args) catch return;
        write(&drivers.serial, line);
    }
}

const bootsel_cmd = "BOOTSEL\n";
var bootsel_match: usize = 0;

pub fn poll() void {
    device.poll(&controller);
    if (controller.drivers()) |drivers| {
        var rx: [16]u8 = undefined;
        const n = drivers.serial.read(&rx);
        for (rx[0..n]) |b| {
            if (b == bootsel_cmd[bootsel_match]) {
                bootsel_match += 1;
                if (bootsel_match == bootsel_cmd.len) {
                    microzig.hal.rom.reset_to_usb_boot();
                }
            } else {
                bootsel_match = if (b == bootsel_cmd[0]) 1 else 0;
            }
        }
    }
}

fn write(serial: *usb.drivers.CDC, bytes: []const u8) void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const sent = serial.write(remaining);
        if (sent == 0) return;
        remaining = remaining[sent..];
        poll();
    }
    _ = serial.flush();
    poll();
}
