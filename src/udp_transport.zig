//! Portable lwIP/MCU UDP transport core implementing `zzdds.transport.Transport`
//! (docs/design/concurrency/mcu-adapter.md).
//!
//! Parameterized over a small `Ops` backend type so that:
//! - Host unit tests drive every edge case deterministically (RX ring overflow,
//!   chained pbuf drop/copy, `unlisten` port-generation invalidation, forced
//!   `PBUF_POOL` exhaustion with RX reserve, `LinkDown` vs `.would_block`,
//!   and multicast L3+L2 refcounting/rollback) with zero hardware dependencies.
//! - Pico 2 W firmware binds `LwipOps` directly to MicroZig's `net.Interface`
//!   and lwIP raw UDP PCBs with zero dynamic allocation on the packet path.

const std = @import("std");
const dds = @import("zzdds");
const transport_if = dds.transport;
const Locator = transport_if.Locator;
const Channel = transport_if.Channel;
const IoVec = transport_if.IoVec;
const SendOutcome = transport_if.SendOutcome;
const ReceiveHandler = transport_if.ReceiveHandler;
const LocatorChangeHandler = transport_if.LocatorChangeHandler;
const Transport = transport_if.Transport;
const ServiceResult = dds.runtime.ServiceResult;

const rx_ring_mod = @import("rx_ring.zig");
const multicast_mod = @import("multicast.zig");

pub const ChainedMode = rx_ring_mod.ChainedMode;
pub const RxStats = rx_ring_mod.RxStats;

pub const SendStatus = enum {
    completed,
    would_block,
    link_down,
    other_error,
};

pub const TxStats = struct {
    tx_packets: u64 = 0,
    tx_bytes: u64 = 0,
    tx_would_block: u32 = 0,
    tx_rx_reserve_blocks: u32 = 0,
    tx_link_down_errors: u32 = 0,
    tx_errors: u32 = 0,
};

pub const TransportConfig = struct {
    max_ports: usize = 4,
    max_handlers_per_port: usize = 8,
    rx_ring_slots: usize = 8,
    rx_slot_bytes: usize = 1500,
    max_udp_payload: usize = 1472,
    pbuf_payload_bytes: usize = 1472,
    min_rx_pbufs: usize = 8,
    chained_mode: ChainedMode = .drop,
    max_multicast_groups: usize = 4,
    multicast_capable: bool = false,
};

pub const RecvSegmentCallback = *const fn (
    ctx: *anyopaque,
    port_slot: u8,
    src_ip: [4]u8,
    src_port: u16,
    segment: []const u8,
    last_fragment: bool,
) void;

pub fn UdpTransportCore(comptime Ops: type, comptime cfg: TransportConfig) type {
    comptime {
        if (cfg.max_ports == 0 or cfg.max_ports > 64) @compileError("max_ports must be in 1..64");
        if (cfg.max_handlers_per_port == 0) @compileError("max_handlers_per_port must be > 0");
    }

    const Ring = rx_ring_mod.RxRing(cfg.rx_ring_slots, cfg.rx_slot_bytes);
    const Chain = rx_ring_mod.ChainAccumulator(cfg.chained_mode, cfg.rx_slot_bytes);
    const Mcast = multicast_mod.MulticastTable(cfg.max_multicast_groups);

    return struct {
        const Self = @This();

        pub const SocketHandle = Ops.SocketHandle;

        const PortSlot = struct {
            active: bool = false,
            port: u16 = 0,
            generation: u32 = 1,
            socket: ?SocketHandle = null,
            handlers: [cfg.max_handlers_per_port]?ReceiveHandler = @splat(null),
            handler_count: usize = 0,
            chain: Chain = .{},

            fn addHandler(self: *PortSlot, handler: ReceiveHandler) !void {
                // Avoid duplicate registration of the exact same handler.
                for (self.handlers) |maybe_h| {
                    if (maybe_h) |h| {
                        if (h.ctx == handler.ctx and h.on_receive == handler.on_receive) return;
                    }
                }
                for (&self.handlers) |*slot| {
                    if (slot.* == null) {
                        slot.* = handler;
                        self.handler_count += 1;
                        return;
                    }
                }
                return error.TooManyHandlers;
            }

            fn removeHandler(self: *PortSlot, handler: ReceiveHandler) bool {
                for (&self.handlers) |*slot| {
                    if (slot.*) |h| {
                        if (h.ctx == handler.ctx and h.on_receive == handler.on_receive) {
                            slot.* = null;
                            self.handler_count -= 1;
                            return true;
                        }
                    }
                }
                return false;
            }
        };

        ops: *Ops,
        metatraffic_unicast_port: u16,
        ports: [cfg.max_ports]PortSlot = @splat(.{}),
        rx_ring: Ring = Ring.init(),
        mcast: Mcast = Mcast.init(true),
        tx_stats: TxStats = .{},
        wake_ctx: ?*anyopaque = null,
        wake_fn: ?*const fn (*anyopaque) void = null,
        locator_change: ?LocatorChangeHandler = null,
        last_ready: bool = false,
        last_ip4: [4]u8 = .{ 0, 0, 0, 0 },

        pub fn init(ops: *Ops, metatraffic_unicast_port: u16) Self {
            const ready = ops.isReady();
            const ip4 = if (ready) ops.localIp4() orelse [4]u8{ 0, 0, 0, 0 } else [4]u8{ 0, 0, 0, 0 };
            return .{
                .ops = ops,
                .metatraffic_unicast_port = metatraffic_unicast_port,
                .last_ready = ready,
                .last_ip4 = ip4,
            };
        }

        pub fn setWakeHook(self: *Self, ctx: *anyopaque, wake_fn: *const fn (*anyopaque) void) void {
            self.wake_ctx = ctx;
            self.wake_fn = wake_fn;
        }

        pub fn transport(self: *Self) Transport {
            return .{
                .ctx = self,
                .vtable = &vtable,
            };
        }

        pub fn rxStats(self: *const Self) RxStats {
            return self.rx_ring.stats;
        }

        pub fn txStats(self: *const Self) TxStats {
            return self.tx_stats;
        }

        pub fn hasPendingRx(self: *const Self) bool {
            return !self.rx_ring.isEmpty();
        }

        pub fn pendingRxCount(self: *const Self) usize {
            return self.rx_ring.len();
        }

        /// Callback target invoked synchronously by `Ops` during NIC polling
        /// (e.g., lwIP `udp_recv`). Never enters `zzdds` or transmits packets.
        pub fn onRecvSegment(
            ctx: *anyopaque,
            port_slot: u8,
            src_ip: [4]u8,
            src_port: u16,
            segment: []const u8,
            last_fragment: bool,
        ) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (port_slot >= cfg.max_ports) return;
            const ps = &self.ports[port_slot];
            if (!ps.active) return;

            const enqueued = self.rx_ring.ingestSegment(
                cfg.chained_mode,
                &ps.chain,
                port_slot,
                ps.generation,
                src_ip,
                src_port,
                segment,
                last_fragment,
            );
            if (enqueued) {
                if (self.wake_fn) |wf| {
                    wf(self.wake_ctx.?);
                }
            }
        }

        /// Drain at most `budget` queued datagrams from the static RX ring into
        /// matching `ReceiveHandler`s. Invoked from `ProgressBackend.service()`
        /// after NIC polling has released lwIP RX `pbuf`s.
        pub fn drainRx(self: *Self, budget: u32) ServiceResult {
            var serviced: u32 = 0;
            while (serviced < budget) {
                const head = self.rx_ring.peek() orelse break;
                const slot_idx = head.port_slot;
                const slot_gen = head.port_generation;
                const src = Locator.udp4(head.src_ip, head.src_port);
                const payload_len: usize = head.len;

                // Copy payload onto the local frame before advancing ring head so
                // a re-entrant callback (or nested poll) can never alias the ring slot.
                var local_buf: [cfg.rx_slot_bytes]u8 = undefined;
                @memcpy(local_buf[0..payload_len], head.data[0..payload_len]);
                self.rx_ring.consumeHead();

                if (slot_idx >= cfg.max_ports) {
                    self.rx_ring.recordStaleDrop();
                    continue;
                }
                const ps = &self.ports[slot_idx];
                if (!ps.active or ps.generation != slot_gen) {
                    self.rx_ring.recordStaleDrop();
                    continue;
                }

                // Snapshot handlers so a handler unlistening itself mid-callback is safe.
                var snapshot: [cfg.max_handlers_per_port]ReceiveHandler = undefined;
                var n: usize = 0;
                for (ps.handlers) |maybe_h| {
                    if (maybe_h) |h| {
                        snapshot[n] = h;
                        n += 1;
                    }
                }
                if (n == 0) {
                    self.rx_ring.recordStaleDrop();
                    continue;
                }

                const ch: Channel = .{
                    .token = @as(u64, slot_idx) + 1,
                    .generation = slot_gen,
                };
                for (snapshot[0..n]) |h| {
                    h.on_receive(h.ctx, local_buf[0..payload_len], src, ch);
                }
                serviced += 1;
            }
            return .{
                .serviced = serviced,
                .more = !self.rx_ring.isEmpty(),
            };
        }

        /// Poll interface readiness/IPv4 address and notify `LocatorChangeHandler`
        /// whenever link state transitions up/down or the IPv4 address changes.
        /// Returns `true` if a locator change notification was dispatched.
        pub fn checkLocatorChange(self: *Self) bool {
            const ready = self.ops.isReady();
            const ip4 = if (ready) self.ops.localIp4() orelse [4]u8{ 0, 0, 0, 0 } else [4]u8{ 0, 0, 0, 0 };
            const changed = (ready != self.last_ready) or (ready and !std.mem.eql(u8, &ip4, &self.last_ip4));
            if (!changed) return false;
            self.last_ready = ready;
            self.last_ip4 = ip4;
            if (self.locator_change) |lc| {
                lc.on_change(lc.ctx);
            }
            return true;
        }

        /// Re-program L2 multicast filter and refresh L3 IGMP memberships after
        /// Wi-Fi rejoin without accumulating duplicate refcounts.
        pub fn refreshMulticastAfterRejoin(self: *Self) !void {
            if (!cfg.multicast_capable) return;
            try self.mcast.refreshAfterRejoin(self.ops);
        }

        fn sendCommon(
            self: *Self,
            socket_override: ?SocketHandle,
            locator: *const Locator,
            iovecs: []const IoVec,
        ) anyerror!SendOutcome {
            const udp4 = switch (locator.*) {
                .udp_v4 => |u| u,
                else => return error.UnsupportedLocatorKind,
            };

            var total: usize = 0;
            for (iovecs) |iov| total += iov.len;
            if (total > cfg.max_udp_payload) return error.MessageTooLarge;

            if (!self.ops.isReady()) {
                self.tx_stats.tx_link_down_errors +%= 1;
                return error.LinkDown;
            }

            // Compute worst-case PBUF_POOL buffers required by this send (including
            // +1 headroom for MicroZig c_netif_linkoutput chained pbuf cloning).
            const data_pbufs: usize = if (total == 0)
                1
            else
                (total + cfg.pbuf_payload_bytes - 1) / cfg.pbuf_payload_bytes;
            const tx_pbufs_needed = data_pbufs + 1;
            const free_pbufs = self.ops.freePbufs();
            if (free_pbufs < cfg.min_rx_pbufs + tx_pbufs_needed) {
                self.tx_stats.tx_rx_reserve_blocks +%= 1;
                self.tx_stats.tx_would_block +%= 1;
                return .would_block;
            }

            return switch (self.ops.sendGather(socket_override, udp4.addr, udp4.port, iovecs, total)) {
                .completed => {
                    self.tx_stats.tx_packets +%= 1;
                    self.tx_stats.tx_bytes +%= total;
                    return .completed;
                },
                .would_block => {
                    self.tx_stats.tx_would_block +%= 1;
                    return .would_block;
                },
                .link_down => {
                    self.tx_stats.tx_link_down_errors +%= 1;
                    return error.LinkDown;
                },
                .other_error => {
                    self.tx_stats.tx_errors +%= 1;
                    return error.SendFailed;
                },
            };
        }

        // ── Transport.Vtable ──────────────────────────────────────────────────

        const vtable: Transport.Vtable = .{
            .capabilities = .{
                .unicast = true,
                .multicast = cfg.multicast_capable,
            },
            .can_reach = vtCanReach,
            .send = vtSend,
            .send_gather = vtSendGather,
            .send_on_channel = vtSendOnChannel,
            .open_channel = vtOpenChannel,
            .listen = vtListen,
            .join_multicast = vtJoinMulticast,
            .leave_multicast = vtLeaveMulticast,
            .unlisten = vtUnlisten,
            .unicast_locators = vtUnicastLocators,
            .set_locator_change_handler = vtSetLocatorChangeHandler,
            .close = vtClose,
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn vtCanReach(_: *anyopaque, locator: *const Locator) bool {
            return switch (locator.*) {
                .udp_v4 => |u| {
                    // Reject loopback (127.0.0.0/8) and unspecified (0.0.0.0): an lwIP
                    // MCU with no loopback netif cannot reach a remote host's advertised
                    // 127.0.0.1, and allowing it causes LocatorSelector to rank loopback
                    // above the peer's reachable LAN IPv4 address.
                    if (u.addr[0] == 127) return false;
                    if (u.addr[0] == 0 and u.addr[1] == 0 and u.addr[2] == 0 and u.addr[3] == 0) return false;
                    if ((u.addr[0] & 0xF0) == 0xE0) return cfg.multicast_capable;
                    return true;
                },
                else => false,
            };
        }

        fn vtSend(ctx: *anyopaque, locator: *const Locator, data: []const u8) anyerror!void {
            const self = of(ctx);
            const iov = [1]IoVec{.{ .base = data.ptr, .len = data.len }};
            const outcome = try self.sendCommon(null, locator, &iov);
            if (outcome == .would_block) return error.WouldBlock;
        }

        fn vtSendGather(ctx: *anyopaque, locator: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
            const self = of(ctx);
            return self.sendCommon(null, locator, iovecs);
        }

        fn vtSendOnChannel(ctx: *anyopaque, channel: Channel, locator: *const Locator, data: []const u8) anyerror!void {
            const self = of(ctx);
            if (channel.isNone()) return error.ChannelClosed;
            const idx: usize = @intCast(channel.token - 1);
            if (idx >= cfg.max_ports) return error.ChannelClosed;
            const ps = &self.ports[idx];
            if (!ps.active or ps.generation != channel.generation or ps.socket == null) {
                return error.ChannelClosed;
            }
            const iov = [1]IoVec{.{ .base = data.ptr, .len = data.len }};
            const outcome = try self.sendCommon(ps.socket, locator, &iov);
            if (outcome == .would_block) return error.WouldBlock;
        }

        fn vtOpenChannel(ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!Channel {
            const self = of(ctx);
            const port = switch (local.*) {
                .udp_v4 => |u| u.port,
                else => return error.UnsupportedLocatorKind,
            };
            switch (remote.*) {
                .udp_v4 => {},
                else => return error.UnsupportedLocatorKind,
            }
            for (self.ports, 0..) |ps, i| {
                if (ps.active and ps.port == port) {
                    return .{
                        .token = @as(u64, i) + 1,
                        .generation = ps.generation,
                    };
                }
            }
            return error.NoRoute;
        }

        fn vtListen(ctx: *anyopaque, locator: *const Locator, handler: ReceiveHandler) anyerror!void {
            const self = of(ctx);
            const port = switch (locator.*) {
                .udp_v4 => |u| u.port,
                else => return error.UnsupportedLocatorKind,
            };

            // Reuse existing bound socket if another handler already listens on `port`.
            for (&self.ports) |*ps| {
                if (ps.active and ps.port == port) {
                    try ps.addHandler(handler);
                    return;
                }
            }

            // Allocate a fresh port slot and bind an underlying UDP socket.
            for (&self.ports, 0..) |*ps, i| {
                if (!ps.active) {
                    const sock = try self.ops.openSocket(port, @intCast(i), onRecvSegment, self);
                    errdefer self.ops.closeSocket(sock);
                    ps.active = true;
                    ps.port = port;
                    ps.socket = sock;
                    ps.handler_count = 0;
                    ps.handlers = @splat(null);
                    ps.chain.reset();
                    try ps.addHandler(handler);
                    return;
                }
            }
            return error.TooManyPorts;
        }

        fn vtUnlisten(ctx: *anyopaque, locator: *const Locator, handler: ReceiveHandler) void {
            const self = of(ctx);
            const port = switch (locator.*) {
                .udp_v4 => |u| u.port,
                else => return,
            };
            for (&self.ports) |*ps| {
                if (ps.active and ps.port == port) {
                    _ = ps.removeHandler(handler);
                    if (ps.handler_count == 0) {
                        if (ps.socket) |sock| {
                            self.ops.closeSocket(sock);
                            ps.socket = null;
                        }
                        ps.active = false;
                        ps.port = 0;
                        ps.chain.reset();
                        // Bump generation so any queued RX ring slots from before
                        // unlisten are discarded even if this slot is immediately reused.
                        ps.generation +%= 1;
                        if (ps.generation == 0) ps.generation = 1;
                    }
                    return;
                }
            }
        }

        fn vtJoinMulticast(ctx: *anyopaque, group: *const Locator) anyerror!void {
            const self = of(ctx);
            if (!cfg.multicast_capable) return error.MulticastUnsupported;
            const ip4 = switch (group.*) {
                .udp_v4 => |u| u.addr,
                else => return error.UnsupportedLocatorKind,
            };
            try self.mcast.join(ip4, self.ops);
        }

        fn vtLeaveMulticast(ctx: *anyopaque, group: *const Locator) void {
            const self = of(ctx);
            if (!cfg.multicast_capable) return;
            const ip4 = switch (group.*) {
                .udp_v4 => |u| u.addr,
                else => return,
            };
            self.mcast.leave(ip4, self.ops);
        }

        fn vtUnicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
            const self = of(ctx);
            out.clearRetainingCapacity();
            if (!self.ops.isReady()) return;
            const ip4 = self.ops.localIp4() orelse return;
            try out.append(alloc, Locator.udp4(ip4, self.metatraffic_unicast_port));
        }

        fn vtSetLocatorChangeHandler(ctx: *anyopaque, handler: ?LocatorChangeHandler) void {
            const self = of(ctx);
            self.locator_change = handler;
        }

        fn vtClose(ctx: *anyopaque) void {
            const self = of(ctx);
            for (&self.ports) |*ps| {
                if (ps.active) {
                    if (ps.socket) |sock| {
                        self.ops.closeSocket(sock);
                        ps.socket = null;
                    }
                    ps.active = false;
                    ps.port = 0;
                    ps.handler_count = 0;
                    ps.handlers = @splat(null);
                    ps.chain.reset();
                    ps.generation +%= 1;
                    if (ps.generation == 0) ps.generation = 1;
                }
            }
        }
    };
}
