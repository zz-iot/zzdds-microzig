//! Refcounted IPv4 L3 (IGMP) and L2 (RFC 1112 multicast MAC) membership table
//! with atomic rollback on partial failure and Wi-Fi rejoin refresh
//! (docs/design/concurrency/mcu-adapter.md#pcb-budget-multicast-and-reconnect).
//!
//! Because 32 IPv4 multicast addresses map to the same Ethernet MAC
//! (`01:00:5E:(b & 0x7F):c:d`), L2 MAC entries are reference-counted separately
//! from L3 IPv4 groups so leaving one group never drops an aliased sibling's
//! L2 filter entry.

const std = @import("std");

pub const mdns_mac: [6]u8 = .{ 0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB };

/// RFC 1112 IPv4 multicast address to Ethernet multicast MAC mapping.
pub fn ipv4ToMulticastMac(ip4: [4]u8) [6]u8 {
    return .{
        0x01,
        0x00,
        0x5E,
        ip4[1] & 0x7F,
        ip4[2],
        ip4[3],
    };
}

pub fn isIpv4Multicast(ip4: [4]u8) bool {
    return (ip4[0] & 0xF0) == 0xE0;
}

pub fn MulticastTable(comptime max_groups: usize) type {
    comptime {
        if (max_groups == 0) @compileError("max_groups must be > 0");
    }

    return struct {
        const Self = @This();

        pub const GroupEntry = struct {
            ip4: [4]u8 = .{ 0, 0, 0, 0 },
            refs: u16 = 0,
        };

        pub const MacEntry = struct {
            mac: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
            refs: u16 = 0,
        };

        /// Always leave +1 room for an optional preserved mDNS MAC.
        pub const max_macs = max_groups + 1;

        groups: [max_groups]GroupEntry = @splat(.{}),
        macs: [max_macs]MacEntry = @splat(.{}),
        preserve_mdns: bool = true,

        pub fn init(preserve_mdns: bool) Self {
            var self: Self = .{ .preserve_mdns = preserve_mdns };
            if (preserve_mdns) {
                self.macs[0] = .{ .mac = mdns_mac, .refs = 1 };
            }
            return self;
        }

        pub fn activeGroupCount(self: *const Self) usize {
            var n: usize = 0;
            for (self.groups) |g| {
                if (g.refs > 0) n += 1;
            }
            return n;
        }

        pub fn activeMacCount(self: *const Self) usize {
            var n: usize = 0;
            for (self.macs) |m| {
                if (m.refs > 0) n += 1;
            }
            return n;
        }

        pub fn groupRefCount(self: *const Self, ip4: [4]u8) u16 {
            for (self.groups) |g| {
                if (g.refs > 0 and std.mem.eql(u8, &g.ip4, &ip4)) return g.refs;
            }
            return 0;
        }

        pub fn macRefCount(self: *const Self, mac: [6]u8) u16 {
            for (self.macs) |m| {
                if (m.refs > 0 and std.mem.eql(u8, &m.mac, &mac)) return m.refs;
            }
            return 0;
        }

        /// Copy all active L2 multicast MACs into `out` and return the populated slice.
        pub fn collectActiveMacs(self: *const Self, out: *[max_macs][6]u8) []const [6]u8 {
            var n: usize = 0;
            for (self.macs) |m| {
                if (m.refs > 0) {
                    out[n] = m.mac;
                    n += 1;
                }
            }
            return out[0..n];
        }

        /// Join `ip4` using `ops` implementing:
        /// - `igmpJoin(ctx, ip4: [4]u8) anyerror!void`
        /// - `igmpLeave(ctx, ip4: [4]u8) void`
        /// - `setMacFilter(ctx, macs: []const [6]u8) anyerror!void`
        ///
        /// Calls `igmpJoin` only on L3 `0 -> 1` transitions and `setMacFilter`
        /// only when the active L2 MAC set changes. If either fails, rolls back
        /// both tables and any applied L3/L2 change cleanly.
        pub fn join(self: *Self, ip4: [4]u8, ops: anytype) !void {
            if (!isIpv4Multicast(ip4)) return error.InvalidMulticastAddress;

            // Existing group: bump L3 refcount only (L2 already accounted for).
            for (&self.groups) |*g| {
                if (g.refs > 0 and std.mem.eql(u8, &g.ip4, &ip4)) {
                    if (g.refs == std.math.maxInt(u16)) return error.RefCountOverflow;
                    g.refs += 1;
                    return;
                }
            }

            const g_slot = self.findFreeGroupSlot() orelse return error.TooManyMulticastGroups;
            const mac = ipv4ToMulticastMac(ip4);
            const mac_lookup = self.findOrAllocMacSlot(mac) orelse return error.TooManyMulticastMacs;

            // 1. Apply L3 IGMP join first.
            try ops.igmpJoin(ip4);

            // 2. Tentatively install L2 MAC refcount; program hardware filter only on 0 -> 1.
            const prev_mac_refs = self.macs[mac_lookup.index].refs;
            self.macs[mac_lookup.index] = .{ .mac = mac, .refs = prev_mac_refs + 1 };
            if (prev_mac_refs == 0) {
                var mac_buf: [max_macs][6]u8 = undefined;
                const active = self.collectActiveMacs(&mac_buf);
                ops.setMacFilter(active) catch |err| {
                    // Roll back both L2 slot and L3 IGMP join.
                    self.macs[mac_lookup.index] = .{};
                    ops.igmpLeave(ip4);
                    return err;
                };
            }

            // 3. Commit L3 table entry.
            self.groups[g_slot] = .{ .ip4 = ip4, .refs = 1 };
        }

        /// Leave `ip4`. Decrements L3 refcount; on `1 -> 0` calls `igmpLeave`
        /// and decrements the L2 MAC refcount (reprogramming L2 filter only on
        /// L2 `1 -> 0`).
        pub fn leave(self: *Self, ip4: [4]u8, ops: anytype) void {
            for (&self.groups) |*g| {
                if (g.refs > 0 and std.mem.eql(u8, &g.ip4, &ip4)) {
                    g.refs -= 1;
                    if (g.refs > 0) return;
                    g.ip4 = .{ 0, 0, 0, 0 };
                    ops.igmpLeave(ip4);

                    const mac = ipv4ToMulticastMac(ip4);
                    for (&self.macs) |*m| {
                        if (m.refs > 0 and std.mem.eql(u8, &m.mac, &mac)) {
                            m.refs -= 1;
                            if (m.refs == 0) {
                                m.mac = .{ 0, 0, 0, 0, 0, 0 };
                                var mac_buf: [max_macs][6]u8 = undefined;
                                const active = self.collectActiveMacs(&mac_buf);
                                ops.setMacFilter(active) catch {};
                            }
                            break;
                        }
                    }
                    return;
                }
            }
        }

        /// Re-apply L2 MAC filter and refresh L3 IGMP state after Wi-Fi rejoin
        /// without accumulating duplicate IGMP refcounts.
        pub fn refreshAfterRejoin(self: *const Self, ops: anytype) !void {
            var mac_buf: [max_macs][6]u8 = undefined;
            const active = self.collectActiveMacs(&mac_buf);
            try ops.setMacFilter(active);
            for (self.groups) |g| {
                if (g.refs > 0) {
                    ops.igmpRefresh(g.ip4);
                }
            }
        }

        fn findFreeGroupSlot(self: *const Self) ?usize {
            for (self.groups, 0..) |g, i| {
                if (g.refs == 0) return i;
            }
            return null;
        }

        fn findOrAllocMacSlot(self: *const Self, mac: [6]u8) ?struct { index: usize } {
            var free_idx: ?usize = null;
            for (self.macs, 0..) |m, i| {
                if (m.refs > 0 and std.mem.eql(u8, &m.mac, &mac)) return .{ .index = i };
                if (m.refs == 0 and free_idx == null) free_idx = i;
            }
            return if (free_idx) |idx| .{ .index = idx } else null;
        }
    };
}
