const std = @import("std");
const microzig = @import("microzig");
const net = @import("net");
const config = @import("wifi_config");
const console = @import("usb_report.zig");
const time = microzig.hal.time;

pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;
pub const usb_serial = "zzdds-pico2-udp";

comptime {
    _ = microzig.export_startup();
}

const port = 17400;
const tag = "ZZDDSUDP";
const Packet = struct {
    source: net.Endpoint,
    payload: [tag.len + 8]u8,
};

// Network callbacks run synchronously during polling. Retain one small packet
// by value, then send from the driver after lwIP has released its receive buffer.
var pending: ?Packet = null;
var chained = false;
var received: u32 = 0;
var sent: u32 = 0;
var dropped: u32 = 0;

pub fn main() void {
    console.init();
    run() catch |err| {
        while (true) {
            console.poll();
            console.emit("zzdds UDP FAIL {s}", .{@errorName(err)});
            for (0..1000) |_| {
                console.poll();
                time.sleep_ms(1);
            }
        }
    };
}

fn run() !void {
    var driver: microzig.hal.drivers.WiFi = .{};
    const wifi = try driver.init(.{});
    var join = try wifi.join(config.ssid, config.password, config.join_opt);
    while (try join.poll()) {
        console.poll();
        time.sleep_ms(10);
    }

    var nic: net.Interface = .{ .link = wifi.link() };
    try nic.init(wifi.mac, try config.nic_options());
    var udp = try net.Udp.init(&nic);
    try udp.bind(port, onReceive);

    var next_report_us: u64 = 0;
    while (true) {
        console.poll();
        nic.poll() catch {
            // Link/network errors are reflected in the periodic status.
        };
        if (pending) |packet| {
            pending = null;
            if (udp.send(&packet.payload, packet.source)) |_| {
                sent +%= 1;
            } else |_| {
                dropped +%= 1;
            }
        }
        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= next_report_us) {
            next_report_us = now_us + std.time.us_per_s;
            const ip: [4]u8 = @bitCast(nic.netif.ip_addr.u_addr.ip4.addr);
            console.emit("zzdds UDP ready={} ip={d}.{d}.{d}.{d}:{d} rx={d} tx={d} drops={d}", .{
                nic.ready(), ip[0], ip[1], ip[2], ip[3], port, received, sent, dropped,
            });
        }
        time.sleep_ms(1);
    }
}

fn onReceive(_: *net.Udp, bytes: []u8, options: net.Udp.RecvOptions) void {
    if (!options.last_fragment) {
        chained = true;
        return;
    }
    const was_chained = chained;
    chained = false;
    if (was_chained or bytes.len != tag.len + 8 or !std.mem.startsWith(u8, bytes, tag)) return;
    received +%= 1;
    if (pending != null) {
        dropped +%= 1;
        return;
    }
    pending = .{ .source = options.src, .payload = bytes[0 .. tag.len + 8].* };
}

export fn lwip_sys_now() u32 {
    return @truncate(time.get_time_since_boot().to_us() / 1000);
}

export fn lwip_rand() u32 {
    return microzig.hal.rand.trng.random_blocking();
}
