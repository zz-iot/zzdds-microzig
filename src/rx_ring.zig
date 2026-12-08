//! Fixed-capacity static RX ring decoupling lwIP `on_recv` callbacks from
//! `zzdds` ingress turns (docs/design/concurrency/mcu-adapter.md#callback-boundary-pbuf-chains-and-ring-ownership).
//!
//! `on_recv` never enters `zzdds` or sends packets; it writes into this ring
//! and calls `wake()`. `MicroZigProgressBackend.service(budget)` drains at most
//! `budget` slots per pass into matching `ReceiveHandler`s after `nic.pollMax`
//! has released lwIP's RX `pbuf`s.

const std = @import("std");

pub const ChainedMode = enum {
    /// Reject any multi-pbuf datagram cleanly: set per-socket `dropping_chain`
    /// on `!last_fragment`, discard through the tail `last_fragment`, and count
    /// `rx_chained_drops` once for the entire chain.
    drop,
    /// Reassemble multi-pbuf segments into a single staging slot up to
    /// `slot_bytes`. If any segment overflows, discard through the tail and
    /// count `rx_oversize_drops` once.
    copy,
};

pub const RxStats = struct {
    enqueued: u64 = 0,
    drained: u64 = 0,
    rx_ring_drops: u32 = 0,
    rx_chained_drops: u32 = 0,
    rx_oversize_drops: u32 = 0,
    rx_stale_drops: u32 = 0,
    rx_ring_high_water: u32 = 0,
};

/// Per-socket state for tracking multi-pbuf chains across `on_recv` callbacks.
/// In `.drop` mode no staging buffer is allocated (0 bytes overhead).
pub fn ChainAccumulator(comptime mode: ChainedMode, comptime slot_bytes: usize) type {
    return struct {
        dropping_chain: bool = false,
        overflowed: bool = false,
        staging_len: usize = 0,
        staging: if (mode == .copy) [slot_bytes]u8 else [0]u8 = undefined,

        pub fn reset(self: *@This()) void {
            self.dropping_chain = false;
            self.overflowed = false;
            self.staging_len = 0;
        }
    };
}

pub fn RxRing(comptime capacity: usize, comptime slot_bytes: usize) type {
    comptime {
        if (capacity == 0) @compileError("RxRing capacity must be > 0");
        if (slot_bytes == 0) @compileError("RxRing slot_bytes must be > 0");
    }

    return struct {
        const Self = @This();

        pub const Slot = struct {
            port_slot: u8 = 0,
            port_generation: u32 = 0,
            src_ip: [4]u8 = .{ 0, 0, 0, 0 },
            src_port: u16 = 0,
            len: u16 = 0,
            data: [slot_bytes]u8 = undefined,

            pub fn slice(self: *const Slot) []const u8 {
                return self.data[0..self.len];
            }
        };

        slots: [capacity]Slot = undefined,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        stats: RxStats = .{},

        pub fn init() Self {
            return .{};
        }

        pub fn reset(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.count = 0;
            self.stats = .{};
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn push(
            self: *Self,
            port_slot: u8,
            port_generation: u32,
            src_ip: [4]u8,
            src_port: u16,
            payload: []const u8,
        ) bool {
            if (payload.len > slot_bytes) {
                self.stats.rx_oversize_drops +%= 1;
                return false;
            }
            if (self.count >= capacity) {
                self.stats.rx_ring_drops +%= 1;
                return false;
            }
            var slot = &self.slots[self.tail];
            slot.port_slot = port_slot;
            slot.port_generation = port_generation;
            slot.src_ip = src_ip;
            slot.src_port = src_port;
            slot.len = @intCast(payload.len);
            @memcpy(slot.data[0..payload.len], payload);
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
            self.stats.enqueued +%= 1;
            const c32: u32 = @intCast(self.count);
            if (c32 > self.stats.rx_ring_high_water) {
                self.stats.rx_ring_high_water = c32;
            }
            return true;
        }

        /// Ingest one lwIP `on_recv` segment according to `mode`. Returns `true`
        /// iff a complete datagram was enqueued (caller should invoke `wake()`).
        pub fn ingestSegment(
            self: *Self,
            comptime mode: ChainedMode,
            chain: *ChainAccumulator(mode, slot_bytes),
            port_slot: u8,
            port_generation: u32,
            src_ip: [4]u8,
            src_port: u16,
            segment: []const u8,
            last_fragment: bool,
        ) bool {
            switch (mode) {
                .drop => {
                    if (!last_fragment) {
                        chain.dropping_chain = true;
                        return false;
                    }
                    if (chain.dropping_chain) {
                        chain.dropping_chain = false;
                        self.stats.rx_chained_drops +%= 1;
                        return false;
                    }
                    return self.push(port_slot, port_generation, src_ip, src_port, segment);
                },
                .copy => {
                    if (chain.staging_len == 0 and !chain.dropping_chain and last_fragment) {
                        // Fast path: single-pbuf datagram, no extra staging copy.
                        return self.push(port_slot, port_generation, src_ip, src_port, segment);
                    }
                    if (!chain.dropping_chain) {
                        if (chain.staging_len + segment.len > slot_bytes) {
                            chain.dropping_chain = true;
                            chain.overflowed = true;
                            chain.staging_len = 0;
                        } else {
                            @memcpy(chain.staging[chain.staging_len..][0..segment.len], segment);
                            chain.staging_len += segment.len;
                        }
                    }
                    if (!last_fragment) return false;
                    if (chain.dropping_chain) {
                        const was_overflow = chain.overflowed;
                        chain.reset();
                        if (was_overflow) {
                            self.stats.rx_oversize_drops +%= 1;
                        } else {
                            self.stats.rx_chained_drops +%= 1;
                        }
                        return false;
                    }
                    const total = chain.staging_len;
                    chain.reset();
                    return self.push(port_slot, port_generation, src_ip, src_port, chain.staging[0..total]);
                },
            }
        }

        /// Peek the oldest slot without advancing the head.
        pub fn peek(self: *const Self) ?*const Slot {
            if (self.count == 0) return null;
            return &self.slots[self.head];
        }

        /// Consume the oldest slot after copying or dispatching it.
        pub fn pop(self: *Self) ?Slot {
            if (self.count == 0) return null;
            const out = self.slots[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            self.stats.drained +%= 1;
            return out;
        }

        /// Advance past the oldest slot without copying its payload buffer.
        pub fn consumeHead(self: *Self) void {
            if (self.count == 0) return;
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            self.stats.drained +%= 1;
        }

        pub fn recordStaleDrop(self: *Self) void {
            self.stats.rx_stale_drops +%= 1;
        }
    };
}
