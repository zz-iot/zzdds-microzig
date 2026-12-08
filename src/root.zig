//! `zzdds-microzig` facade module.
//!
//! Re-exports `zzdds` alongside the portable MCU adapter building blocks:
//! - `BoundedFreeList`: reclaiming first-fit coalescing static-buffer allocator
//! - `RxRing`, `ChainAccumulator`, `ChainedMode`: static RX ring & chained-pbuf modes
//! - `MulticastTable`: refcounted L3 IGMP + L2 MAC alias table with rollback
//! - `UdpTransportCore`: generic `zzdds.transport.Transport` over an MCU socket backend
//! - `ProgressBackendAdapter`: bounded `zzdds.runtime.ProgressBackend`
//!
//! When built for a MicroZig firmware target (with `microzig` and `net` imports),
//! also exposes `LwipOps` and `PicoPlatform` helpers implementing the exact
//! 6-step factory wiring from `docs/design/concurrency/mcu-adapter.md`.

const std = @import("std");
const builtin = @import("builtin");

pub const zzdds = @import("zzdds");
pub const allocator = @import("allocator.zig");
pub const rx_ring = @import("rx_ring.zig");
pub const multicast = @import("multicast.zig");
pub const udp_transport = @import("udp_transport.zig");
pub const progress_backend = @import("progress_backend.zig");
pub const stack_watermark = @import("stack_watermark.zig");
pub const cyw43_mcast = @import("cyw43_mcast.zig");

pub const BoundedFreeList = allocator.BoundedFreeList;
pub const RxRing = rx_ring.RxRing;
pub const ChainedMode = rx_ring.ChainedMode;
pub const RxStats = rx_ring.RxStats;
pub const MulticastTable = multicast.MulticastTable;
pub const UdpTransportCore = udp_transport.UdpTransportCore;
pub const TransportConfig = udp_transport.TransportConfig;
pub const SendStatus = udp_transport.SendStatus;
pub const TxStats = udp_transport.TxStats;
pub const ProgressBackendAdapter = progress_backend.ProgressBackendAdapter;
pub const BackendStats = progress_backend.BackendStats;
pub const Watermark = stack_watermark.Watermark;
pub const Cyw43McastHook = cyw43_mcast.Cyw43McastHook;

pub const has_microzig_net = builtin.os.tag == .freestanding;

pub const LwipOps = if (has_microzig_net) @import("lwip_ops.zig").LwipOps else void;

pub fn LwipUdpTransport(comptime cfg: TransportConfig) type {
    if (!has_microzig_net) @compileError("LwipUdpTransport is only available on MicroZig freestanding targets");
    return UdpTransportCore(LwipOps, cfg);
}

pub fn MicroZigProgressBackend(comptime cfg: TransportConfig) type {
    if (!has_microzig_net) @compileError("MicroZigProgressBackend is only available on MicroZig freestanding targets");
    return ProgressBackendAdapter(LwipUdpTransport(cfg), LwipOps);
}

/// RP2350 / MicroZig freestanding platform hooks (monotonic clock, TRNG entropy,
/// listener-identity allocator, and `lwip_sys_now` / `lwip_rand` exports).
pub const pico_platform = if (has_microzig_net) struct {
    const microzig = @import("microzig");
    const Clock = zzdds.util.time.Clock;

    const clock_vtable: Clock.Vtable = .{
        .now_ns = monoNowNs,
        .sleep_ns = monoSleepNs,
    };

    var clock_dummy: u8 = 0;

    pub fn monotonicClock() Clock {
        return .{ .ctx = &clock_dummy, .vtable = &clock_vtable };
    }

    fn monoNowNs(_: *anyopaque) i64 {
        return @as(i64, @intCast(microzig.hal.time.get_time_since_boot().to_us())) * 1000;
    }

    fn monoSleepNs(_: *anyopaque, ns: i64) void {
        if (ns <= 0) return;
        const us: u64 = @intCast(@divTrunc(ns, 1000));
        if (us > 0) microzig.hal.time.sleep_us(us);
    }

    fn fillEntropy(buf: []u8) void {
        var i: usize = 0;
        while (i < buf.len) {
            const word = microzig.hal.rand.trng.random_blocking();
            const bytes: [4]u8 = @bitCast(word);
            const n = @min(4, buf.len - i);
            @memcpy(buf[i..][0..n], bytes[0..n]);
            i += n;
        }
    }

    /// Install all three `zzdds` freestanding platform hooks (Step 1 of
    /// `mcu-adapter.md#packaging-and-factory-wiring`).
    pub fn configureZzdds(alloc: std.mem.Allocator) void {
        zzdds.util.time.configureFreestandingClocks(monotonicClock(), null);
        zzdds.util.guid_gen.configureFreestandingEntropy(fillEntropy);
        zzdds.util.listener_identity.configureFreestandingAllocator(alloc);
    }

    /// Call from a `comptime` block in the firmware root to export `lwip_sys_now`
    /// and `lwip_rand` required by MicroZig's lwIP port.
    pub fn exportLwipSyms() void {
        const Syms = struct {
            export fn lwip_sys_now() u32 {
                return @truncate(microzig.hal.time.get_time_since_boot().to_us() / 1000);
            }
            export fn lwip_rand() u32 {
                return microzig.hal.rand.trng.random_blocking();
            }
        };
        _ = Syms;
    }
} else struct {};
