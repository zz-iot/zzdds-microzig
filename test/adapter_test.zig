const std = @import("std");
const adapter = @import("zzdds_microzig");
const dds = adapter.zzdds;
const Locator = dds.transport.Locator;
const Channel = dds.transport.Channel;
const IoVec = dds.transport.IoVec;
const ReceiveHandler = dds.transport.ReceiveHandler;
const LocatorChangeHandler = dds.transport.LocatorChangeHandler;
const BoundedFreeList = adapter.BoundedFreeList;
const RxRing = adapter.RxRing;
const ChainedMode = adapter.ChainedMode;
const MulticastTable = adapter.MulticastTable;
const UdpTransportCore = adapter.UdpTransportCore;
const TransportConfig = adapter.TransportConfig;
const SendStatus = adapter.SendStatus;
const ProgressBackendAdapter = adapter.ProgressBackendAdapter;

// ── 1. BoundedFreeList reclaiming allocator tests ─────────────────────────────

test "BoundedFreeList reclaims, coalesces, and caps live memory under steady churn" {
    var backing: [8192]u8 align(16) = undefined;
    var fl = BoundedFreeList.init(&backing);
    const alloc = fl.allocator();

    // Allocate 3 adjacent blocks, free middle, then left, then right -> 1 coalesced free block.
    const a = try alloc.alloc(u8, 512);
    const b = try alloc.alloc(u8, 512);
    const c = try alloc.alloc(u8, 512);
    @memset(a, 0xAA);
    @memset(b, 0xBB);
    @memset(c, 0xCC);
    const peak_3 = fl.stats().live_bytes;
    try std.testing.expect(peak_3 >= 1536);

    alloc.free(b);
    alloc.free(a);
    alloc.free(c);

    const after_free = fl.stats();
    try std.testing.expectEqual(@as(usize, 0), after_free.live_bytes);
    try std.testing.expectEqual(@as(usize, 1), after_free.free_blocks);
    try std.testing.expectEqual(peak_3, after_free.high_water_bytes);

    // 500 cycles of 2 KiB alloc/free inside an 8 KiB arena must never OOM.
    for (0..500) |i| {
        const buf = try alloc.alloc(u8, 2048);
        buf[0] = @truncate(i);
        buf[2047] = @truncate(i ^ 0x5A);
        alloc.free(buf);
    }
    try std.testing.expectEqual(@as(u32, 0), fl.stats().alloc_failures);
    try std.testing.expectEqual(@as(usize, 0), fl.stats().live_bytes);
    try std.testing.expectEqual(@as(usize, 1), fl.stats().free_blocks);

    // Over-aligned allocation and in-place resize / remap.
    const aligned = try alloc.alignedAlloc(u8, .@"32", 64);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(aligned.ptr) % 32);
    @memset(aligned, 0x42);
    const grown = try alloc.realloc(aligned, 256);
    try std.testing.expectEqual(@as(u8, 0x42), grown[0]);
    try std.testing.expectEqual(@as(u8, 0x42), grown[63]);
    alloc.free(grown);
    try std.testing.expectEqual(@as(usize, 0), fl.stats().live_bytes);

    // OOM increments alloc_failures cleanly.
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 16384));
    try std.testing.expectEqual(@as(u32, 1), fl.stats().alloc_failures);
}

// ── 2. RX ring overflow & chained pbuf modes ──────────────────────────────────

test "RxRing overflow, high-water, and oversize drop accounting" {
    var ring = RxRing(4, 64).init();

    // Oversize datagram is dropped without consuming a slot.
    const big: [65]u8 = @splat(0x11);
    try std.testing.expect(!ring.push(0, 1, .{ 10, 0, 0, 1 }, 7410, &big));
    try std.testing.expectEqual(@as(u32, 1), ring.stats.rx_oversize_drops);
    try std.testing.expectEqual(@as(usize, 0), ring.len());

    // Fill 4 slots and push 3 extras -> 3 ring drops, high_water == 4.
    for (0..7) |i| {
        const msg = [1]u8{@intCast(i)};
        const ok = ring.push(0, 1, .{ 10, 0, 0, 2 }, 7410, &msg);
        try std.testing.expectEqual(i < 4, ok);
    }
    try std.testing.expectEqual(@as(u32, 4), ring.stats.rx_ring_high_water);
    try std.testing.expectEqual(@as(u32, 3), ring.stats.rx_ring_drops);

    // FIFO order preserved for the first 4 datagrams.
    for (0..4) |i| {
        const slot = ring.pop().?;
        try std.testing.expectEqual(@as(u8, @intCast(i)), slot.slice()[0]);
    }
    try std.testing.expect(ring.isEmpty());
}

test "RxRing chained pbuf Drop mode counts entire chain once and recovers cleanly" {
    var ring = RxRing(4, 64).init();
    var chain: adapter.rx_ring.ChainAccumulator(.drop, 64) = .{};

    // 3-segment chain: first two !last_fragment, third last_fragment.
    try std.testing.expect(!ring.ingestSegment(.drop, &chain, 0, 1, .{ 10, 0, 0, 1 }, 5000, "part1", false));
    try std.testing.expect(!ring.ingestSegment(.drop, &chain, 0, 1, .{ 10, 0, 0, 1 }, 5000, "part2", false));
    try std.testing.expect(!ring.ingestSegment(.drop, &chain, 0, 1, .{ 10, 0, 0, 1 }, 5000, "tail3", true));
    try std.testing.expectEqual(@as(u32, 1), ring.stats.rx_chained_drops);
    try std.testing.expect(ring.isEmpty());

    // Next single-pbuf datagram must enqueue cleanly.
    try std.testing.expect(ring.ingestSegment(.drop, &chain, 0, 1, .{ 10, 0, 0, 1 }, 5000, "good", true));
    const got = ring.pop().?;
    try std.testing.expectEqualStrings("good", got.slice());
}

test "RxRing chained pbuf Copy mode reassembles chains and handles oversize chains" {
    var ring = RxRing(4, 16).init();
    var chain: adapter.rx_ring.ChainAccumulator(.copy, 16) = .{};

    // 3-segment chain fitting within 16 bytes.
    try std.testing.expect(!ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "hello", false));
    try std.testing.expect(!ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "_", false));
    try std.testing.expect(ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "world", true));
    try std.testing.expectEqual(@as(u32, 0), ring.stats.rx_oversize_drops);
    const got = ring.pop().?;
    try std.testing.expectEqualStrings("hello_world", got.slice());

    // Overflowing 3-segment chain (> 16 bytes) discards through tail and counts once.
    try std.testing.expect(!ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "0123456789", false));
    try std.testing.expect(!ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "abcdefghij", false));
    try std.testing.expect(!ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "tail", true));
    try std.testing.expectEqual(@as(u32, 1), ring.stats.rx_oversize_drops);
    try std.testing.expect(ring.isEmpty());

    // Subsequent single-pbuf packet succeeds cleanly.
    try std.testing.expect(ring.ingestSegment(.copy, &chain, 1, 2, .{ 10, 0, 0, 1 }, 5000, "ok", true));
    try std.testing.expectEqualStrings("ok", ring.pop().?.slice());
}

// ── 3. Multicast L3 + L2 MAC alias refcounting and rollback ───────────────────

test "MulticastTable refcounts aliased L2 MACs and rolls back on filter failure" {
    const FakeMcastOps = struct {
        igmp_joins: u32 = 0,
        igmp_leaves: u32 = 0,
        igmp_refreshes: u32 = 0,
        filter_calls: u32 = 0,
        last_filter_count: usize = 0,
        fail_next_filter: bool = false,

        pub fn igmpJoin(self: *@This(), _: [4]u8) !void {
            self.igmp_joins += 1;
        }
        pub fn igmpLeave(self: *@This(), _: [4]u8) void {
            self.igmp_leaves += 1;
        }
        pub fn igmpRefresh(self: *@This(), _: [4]u8) void {
            self.igmp_refreshes += 1;
        }
        pub fn setMacFilter(self: *@This(), macs: []const [6]u8) !void {
            if (self.fail_next_filter) {
                self.fail_next_filter = false;
                return error.WifiBusy;
            }
            self.filter_calls += 1;
            self.last_filter_count = macs.len;
        }
    };

    var ops: FakeMcastOps = .{};
    var tbl = MulticastTable(4).init(true); // preserves mDNS MAC
    try std.testing.expectEqual(@as(usize, 1), tbl.activeMacCount());

    // Two distinct IPv4 multicast groups that alias to the SAME RFC 1112 MAC:
    // 239.255.0.1 and 239.127.0.1 -> 01:00:5E:7F:00:01
    const g1 = [4]u8{ 239, 255, 0, 1 };
    const g2 = [4]u8{ 239, 127, 0, 1 };
    const shared_mac = adapter.multicast.ipv4ToMulticastMac(g1);
    try std.testing.expectEqualSlices(u8, &shared_mac, &adapter.multicast.ipv4ToMulticastMac(g2));

    try tbl.join(g1, &ops);
    try std.testing.expectEqual(@as(u32, 1), ops.igmp_joins);
    try std.testing.expectEqual(@as(u32, 1), ops.filter_calls);
    try std.testing.expectEqual(@as(usize, 2), ops.last_filter_count); // mDNS + shared_mac

    // Duplicate join of g1 bumps L3 refcount only (no extra IGMP or L2 calls).
    try tbl.join(g1, &ops);
    try std.testing.expectEqual(@as(u16, 2), tbl.groupRefCount(g1));
    try std.testing.expectEqual(@as(u32, 1), ops.igmp_joins);
    try std.testing.expectEqual(@as(u32, 1), ops.filter_calls);

    // Joining aliased g2 calls igmpJoin, bumps L2 MAC refcount to 2, does NOT reprogram filter.
    try tbl.join(g2, &ops);
    try std.testing.expectEqual(@as(u32, 2), ops.igmp_joins);
    try std.testing.expectEqual(@as(u32, 1), ops.filter_calls);
    try std.testing.expectEqual(@as(u16, 2), tbl.macRefCount(shared_mac));

    // Leaving g1 twice removes g1's L3 entry but keeps shared_mac active for g2.
    tbl.leave(g1, &ops);
    try std.testing.expectEqual(@as(u32, 0), ops.igmp_leaves);
    tbl.leave(g1, &ops);
    try std.testing.expectEqual(@as(u32, 1), ops.igmp_leaves);
    try std.testing.expectEqual(@as(u32, 1), ops.filter_calls); // L2 MAC still ref=1
    try std.testing.expectEqual(@as(u16, 1), tbl.macRefCount(shared_mac));

    // Simulated L2 filter failure on a brand new MAC rolls back IGMP + L2 cleanly.
    const g3 = [4]u8{ 239, 255, 0, 2 };
    ops.fail_next_filter = true;
    try std.testing.expectError(error.WifiBusy, tbl.join(g3, &ops));
    try std.testing.expectEqual(@as(u32, 3), ops.igmp_joins);
    try std.testing.expectEqual(@as(u32, 2), ops.igmp_leaves); // rolled back!
    try std.testing.expectEqual(@as(u16, 0), tbl.groupRefCount(g3));
    try std.testing.expectEqual(@as(u16, 0), tbl.macRefCount(adapter.multicast.ipv4ToMulticastMac(g3)));

    // Rejoin refresh re-programs L2 filter and refreshes active L3 group (g2) without leaking refs.
    try tbl.refreshAfterRejoin(&ops);
    try std.testing.expectEqual(@as(u32, 2), ops.filter_calls);
    try std.testing.expectEqual(@as(u32, 1), ops.igmp_refreshes);
    try std.testing.expectEqual(@as(u16, 1), tbl.groupRefCount(g2));

    // Leaving g2 drops shared_mac to 0 and reprograms filter back to mDNS only.
    tbl.leave(g2, &ops);
    try std.testing.expectEqual(@as(u32, 3), ops.igmp_leaves);
    try std.testing.expectEqual(@as(u32, 3), ops.filter_calls);
    try std.testing.expectEqual(@as(usize, 1), ops.last_filter_count); // mDNS preserved
}

// ── Scripted MockOps for UdpTransportCore + ProgressBackendAdapter ────────────

const ScriptedBus = struct {
    const WirePacket = struct {
        src_ip: [4]u8,
        src_port: u16,
        dst_ip: [4]u8,
        dst_port: u16,
        len: usize,
        data: [1500]u8,
    };

    const NodeQueue = struct {
        ip4: [4]u8,
        packets: std.ArrayListUnmanaged(WirePacket) = .empty,
    };

    alloc: std.mem.Allocator,
    nodes: [2]NodeQueue,

    fn init(alloc: std.mem.Allocator, ip_a: [4]u8, ip_b: [4]u8) ScriptedBus {
        return .{
            .alloc = alloc,
            .nodes = .{
                .{ .ip4 = ip_a },
                .{ .ip4 = ip_b },
            },
        };
    }

    fn deinit(self: *ScriptedBus) void {
        for (&self.nodes) |*n| n.packets.deinit(self.alloc);
    }

    fn enqueue(self: *ScriptedBus, pkt: WirePacket) void {
        for (&self.nodes) |*n| {
            if (std.mem.eql(u8, &n.ip4, &pkt.dst_ip)) {
                n.packets.append(self.alloc, pkt) catch {};
            }
        }
    }
};

const ScriptedOps = struct {
    pub const SocketHandle = usize;

    const Sock = struct {
        active: bool = false,
        port: u16 = 0,
        port_slot: u8 = 0,
        cb: ?adapter.udp_transport.RecvSegmentCallback = null,
        cb_ctx: ?*anyopaque = null,
    };

    bus: ?*ScriptedBus = null,
    node_idx: usize = 0,
    ready: bool = true,
    ip4: [4]u8 = .{ 192, 168, 1, 10 },
    free_pbufs: usize = 32,
    force_send_status: ?SendStatus = null,
    now_ns: i64 = 1_000_000_000,
    socks: [6]Sock = @splat(.{}),
    igmp_joins: u32 = 0,
    igmp_leaves: u32 = 0,

    pub fn isReady(self: *const ScriptedOps) bool {
        return self.ready;
    }

    pub fn localIp4(self: *const ScriptedOps) ?[4]u8 {
        if (!self.ready) return null;
        return self.ip4;
    }

    pub fn freePbufs(self: *const ScriptedOps) usize {
        return self.free_pbufs;
    }

    pub fn nowNs(self: *const ScriptedOps) i64 {
        return self.now_ns;
    }

    pub fn sleepShortUs(self: *ScriptedOps, us: u64) void {
        self.now_ns += @as(i64, @intCast(us)) * 1000;
    }

    pub fn openSocket(
        self: *ScriptedOps,
        port: u16,
        port_slot: u8,
        cb: adapter.udp_transport.RecvSegmentCallback,
        cb_ctx: *anyopaque,
    ) !SocketHandle {
        for (&self.socks, 0..) |*s, idx| {
            if (!s.active) {
                s.* = .{
                    .active = true,
                    .port = port,
                    .port_slot = port_slot,
                    .cb = cb,
                    .cb_ctx = cb_ctx,
                };
                return idx;
            }
        }
        return error.OutOfMemory;
    }

    pub fn closeSocket(self: *ScriptedOps, handle: SocketHandle) void {
        if (handle < self.socks.len) self.socks[handle] = .{};
    }

    pub fn sendGather(
        self: *ScriptedOps,
        socket_override: ?SocketHandle,
        dst_ip: [4]u8,
        dst_port: u16,
        iovecs: []const IoVec,
        total: usize,
    ) SendStatus {
        if (self.force_send_status) |st| return st;
        if (!self.ready) return .link_down;
        if (self.bus) |bus| {
            var pkt: ScriptedBus.WirePacket = .{
                .src_ip = self.ip4,
                .src_port = if (socket_override) |h| self.socks[h].port else 40000,
                .dst_ip = dst_ip,
                .dst_port = dst_port,
                .len = total,
                .data = undefined,
            };
            var off: usize = 0;
            for (iovecs) |iov| {
                @memcpy(pkt.data[off..][0..iov.len], iov.base[0..iov.len]);
                off += iov.len;
            }
            bus.enqueue(pkt);
        }
        return .completed;
    }

    pub fn pollMax(self: *ScriptedOps, max_frames: usize) !usize {
        const bus = self.bus orelse return 0;
        var q = &bus.nodes[self.node_idx].packets;
        var polled: usize = 0;
        while (polled < max_frames and q.items.len > 0) {
            const pkt = q.orderedRemove(0);
            polled += 1;
            for (self.socks) |s| {
                if (s.active and s.port == pkt.dst_port) {
                    if (s.cb) |cb| {
                        cb(s.cb_ctx.?, s.port_slot, pkt.src_ip, pkt.src_port, pkt.data[0..pkt.len], true);
                    }
                    break;
                }
            }
        }
        return polled;
    }

    pub fn igmpJoin(self: *ScriptedOps, _: [4]u8) !void {
        self.igmp_joins += 1;
    }
    pub fn igmpLeave(self: *ScriptedOps, _: [4]u8) void {
        self.igmp_leaves += 1;
    }
    pub fn igmpRefresh(_: *ScriptedOps, _: [4]u8) void {}
    pub fn setMacFilter(_: *ScriptedOps, _: []const [6]u8) !void {}
};

// ── 4. unlisten + port reuse invalidation & multi-handler fan-out ─────────────

test "UdpTransportCore invalidates stale queued RX slots across unlisten and port reuse" {
    const T = UdpTransportCore(ScriptedOps, .{ .rx_ring_slots = 8, .rx_slot_bytes = 256 });
    var ops: ScriptedOps = .{};
    var tr = T.init(&ops, 7410);
    const transport = tr.transport();

    const Counter = struct {
        count: u32 = 0,
        last_byte: u8 = 0,
        fn onRecv(ctx: *anyopaque, data: []const u8, _: Locator, _: Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (data.len > 0) self.last_byte = data[0];
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = onRecv };
        }
    };

    var h1: Counter = .{};
    var h2: Counter = .{};
    var h_new: Counter = .{};
    const loc7410 = Locator.udp4(.{ 0, 0, 0, 0 }, 7410);

    // Register two handlers on the same port 7410 (e.g., SPDP + SEDP).
    try transport.listen(&loc7410, h1.handler());
    try transport.listen(&loc7410, h2.handler());

    // Simulate one packet arriving on port slot 0; both handlers must see it.
    T.onRecvSegment(&tr, 0, .{ 192, 168, 1, 99 }, 7410, &[_]u8{0x11}, true);
    const r1 = tr.drainRx(4);
    try std.testing.expectEqual(@as(u32, 1), r1.serviced);
    try std.testing.expectEqual(@as(u32, 1), h1.count);
    try std.testing.expectEqual(@as(u32, 1), h2.count);

    // Unlisten h1 only: h2 stays active and continues receiving.
    transport.unlisten(&loc7410, h1.handler());
    T.onRecvSegment(&tr, 0, .{ 192, 168, 1, 99 }, 7410, &[_]u8{0x22}, true);
    _ = tr.drainRx(4);
    try std.testing.expectEqual(@as(u32, 1), h1.count);
    try std.testing.expectEqual(@as(u32, 2), h2.count);

    // Enqueue 2 packets BEFORE unlistening h2, then unlisten h2 and immediately
    // re-listen on the same port 7410 with h_new. The 2 stale queued packets MUST
    // be discarded rather than delivered to h_new!
    T.onRecvSegment(&tr, 0, .{ 192, 168, 1, 99 }, 7410, &[_]u8{0xAA}, true);
    T.onRecvSegment(&tr, 0, .{ 192, 168, 1, 99 }, 7410, &[_]u8{0xBB}, true);
    transport.unlisten(&loc7410, h2.handler());
    try transport.listen(&loc7410, h_new.handler());

    // Enqueue one fresh packet after re-listen.
    T.onRecvSegment(&tr, 0, .{ 192, 168, 1, 99 }, 7410, &[_]u8{0xCC}, true);
    const r2 = tr.drainRx(8);
    try std.testing.expectEqual(@as(u32, 1), r2.serviced);
    try std.testing.expectEqual(@as(u32, 2), tr.rxStats().rx_stale_drops);
    try std.testing.expectEqual(@as(u32, 1), h_new.count);
    try std.testing.expectEqual(@as(u8, 0xCC), h_new.last_byte);
    transport.close();
}

// ── 5. PBUF_POOL RX reserve, LinkDown vs would_block, and locator change ──────

test "UdpTransportCore enforces PBUF_POOL RX reserve and LinkDown vs would_block" {
    const T = UdpTransportCore(ScriptedOps, .{
        .min_rx_pbufs = 8,
        .pbuf_payload_bytes = 1472,
    });
    var ops: ScriptedOps = .{ .free_pbufs = 32, .ready = true };
    var tr = T.init(&ops, 7410);
    const transport = tr.transport();

    const dst = Locator.udp4(.{ 192, 168, 1, 20 }, 7410);
    const payload = "hello rtps";
    const iov = [1]IoVec{.{ .base = payload.ptr, .len = payload.len }};

    // Normal send succeeds.
    try std.testing.expectEqual(dds.transport.SendOutcome.completed, try transport.sendGather(&dst, &iov));

    // Loopback (127.0.0.1) and unspecified (0.0.0.0) must NOT be reachable so
    // LocatorSelector never picks a remote Linux host's 127.0.0.1 over its LAN IP.
    const lo = Locator.udp4(.{ 127, 0, 0, 1 }, 7410);
    const unspec = Locator.udp4(.{ 0, 0, 0, 0 }, 7410);
    try std.testing.expect(!transport.canReach(&lo));
    try std.testing.expect(!transport.canReach(&unspec));
    try std.testing.expect(transport.canReach(&dst));

    // PBUF_POOL drops to 9 (< min_rx_pbufs=8 + tx_pbufs_needed=2): returns .would_block
    // without touching the last 8 RX buffers.
    ops.free_pbufs = 9;
    try std.testing.expectEqual(dds.transport.SendOutcome.would_block, try transport.sendGather(&dst, &iov));
    try std.testing.expectEqual(@as(u32, 1), tr.txStats().tx_rx_reserve_blocks);
    try std.testing.expectEqual(@as(u32, 0), tr.txStats().tx_link_down_errors);

    // Exactly at threshold (10 >= 8 + 2): allowed.
    ops.free_pbufs = 10;
    try std.testing.expectEqual(dds.transport.SendOutcome.completed, try transport.sendGather(&dst, &iov));

    // Link down -> error.LinkDown (NEVER .would_block), unicastLocators returns empty.
    ops.ready = false;
    try std.testing.expectError(error.LinkDown, transport.sendGather(&dst, &iov));
    try std.testing.expectEqual(@as(u32, 1), tr.txStats().tx_link_down_errors);
    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(std.testing.allocator);
    try transport.unicastLocators(&locs, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), locs.items.len);

    // Race where ready() is true but lwIP returns ERR_IF/ERR_RTE (.link_down) -> error.LinkDown.
    ops.ready = true;
    ops.force_send_status = .link_down;
    try std.testing.expectError(error.LinkDown, transport.sendGather(&dst, &iov));
    try std.testing.expectEqual(@as(u32, 2), tr.txStats().tx_link_down_errors);

    // LocatorChangeHandler triggers on IP change.
    const ChangeTracker = struct {
        changes: u32 = 0,
        fn onChange(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.changes += 1;
        }
    };
    var tracker: ChangeTracker = .{};
    transport.setLocatorChangeHandler(.{ .ctx = &tracker, .on_change = ChangeTracker.onChange });
    ops.ip4 = .{ 192, 168, 1, 55 };
    try std.testing.expect(tr.checkLocatorChange());
    try std.testing.expectEqual(@as(u32, 1), tracker.changes);
    try std.testing.expect(!tr.checkLocatorChange());
}

// ── 6. End-to-end unicast SPDP+SEDP + forced PBUF_POOL exhaustion recovery ────

test "Two zzdds participants over UdpTransportCore recover from PBUF_POOL exhaustion on fragment 1 and HEARTBEAT_FRAG" {
    const T = UdpTransportCore(ScriptedOps, .{
        .rx_ring_slots = 16,
        .rx_slot_bytes = 1500,
        .min_rx_pbufs = 8,
        .multicast_capable = false,
    });
    const Backend = ProgressBackendAdapter(T, ScriptedOps);

    var bus = ScriptedBus.init(std.testing.allocator, .{ 10, 0, 0, 1 }, .{ 10, 0, 0, 2 });
    defer bus.deinit();

    var arena_a_buf: [160 * 1024]u8 align(16) = undefined;
    var arena_b_buf: [160 * 1024]u8 align(16) = undefined;
    var arena_a = BoundedFreeList.init(&arena_a_buf);
    var arena_b = BoundedFreeList.init(&arena_b_buf);
    const alloc_a = arena_a.allocator();
    const alloc_b = arena_b.allocator();

    var ops_a: ScriptedOps = .{ .bus = &bus, .node_idx = 0, .ip4 = .{ 10, 0, 0, 1 } };
    var ops_b: ScriptedOps = .{ .bus = &bus, .node_idx = 1, .ip4 = .{ 10, 0, 0, 2 } };

    var tr_a = T.init(&ops_a, 7410);
    var tr_b = T.init(&ops_b, 7410);
    var be_a = Backend.init(&tr_a, &ops_a, 6);
    var be_b = Backend.init(&tr_b, &ops_b, 6);
    be_a.bindTransportWake();
    be_b.bindTransportWake();

    const ClockShim = struct {
        fn nowNs(ctx: *anyopaque) i64 {
            const ops: *const ScriptedOps = @ptrCast(@alignCast(ctx));
            return ops.now_ns;
        }
        fn sleepNs(ctx: *anyopaque, ns: i64) void {
            const ops: *ScriptedOps = @ptrCast(@alignCast(ctx));
            if (ns > 0) ops.now_ns += ns;
        }
        const vt: dds.util.time.Clock.Vtable = .{ .now_ns = nowNs, .sleep_ns = sleepNs };
    };

    var rt_a = dds.runtime.Runtime.init(.{ .ctx = &ops_a, .vtable = &ClockShim.vt }, be_a.progressBackend(), .{ .mode = .manual });
    defer rt_a.deinit();
    defer rt_a.releaseOwner();

    var rt_b = dds.runtime.Runtime.init(.{ .ctx = &ops_b, .vtable = &ClockShim.vt }, be_b.progressBackend(), .{ .mode = .manual });
    defer rt_b.deinit();
    defer rt_b.releaseOwner();

    const disc_a = try dds.combined_discovery.SpdpSedpDiscovery.init(alloc_a, tr_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try dds.combined_discovery.SpdpSedpDiscovery.init(alloc_b, tr_b.transport(), 0, 500);
    defer disc_b.deinit();

    const fac_a = try dds.dcps.DomainParticipantFactoryImpl.init(alloc_a, tr_a.transport(), disc_a.toDiscovery(), .{}, .host_based, .{});
    defer fac_a.deinit();
    try fac_a.selectRuntime(&rt_a);

    const fac_b = try dds.dcps.DomainParticipantFactoryImpl.init(alloc_b, tr_b.transport(), disc_b.toDiscovery(), .{}, .host_based, .{});
    defer fac_b.deinit();
    try fac_b.selectRuntime(&rt_b);

    var cfg_a = dds.config.Config.constrainedDefaults();
    cfg_a.discovery.multicast_enabled = false;
    cfg_a.discovery.initial_peers = &.{"10.0.0.2:7410"};
    cfg_a.rtps.fragment_size = 1280;

    var cfg_b = dds.config.Config.constrainedDefaults();
    cfg_b.discovery.multicast_enabled = false;
    cfg_b.discovery.initial_peers = &.{"10.0.0.1:7410"};
    cfg_b.rtps.fragment_size = 1280;
    cfg_b.rtps.reassembly_max_bytes = 32 * 1024;

    const dp_a_impl = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_a, null) orelse
        return error.CreateParticipantAFailed;
    const dp_b_impl = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_b, null) orelse
        return error.CreateParticipantBFailed;

    const dp_a = dp_a_impl.toDDSParticipant();
    const dp_b = dp_b_impl.toDDSParticipant();

    const topic_a = dp_a.create_topic("PressureTopic", "RawBytes", .{}, null, 0);
    const topic_b = dp_b.create_topic("PressureTopic", "RawBytes", .{}, null, 0);
    const pub_a = dp_a.create_publisher(.{}, null, 0);
    const sub_b = dp_b.create_subscriber(.{}, null, 0);

    var wqos: dds.DDS.DataWriterQos = .{};
    wqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    wqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    wqos.history.depth = 1;

    var rqos: dds.DDS.DataReaderQos = .{};
    rqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    rqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    rqos.history.depth = 1;

    const dw = pub_a.create_datawriter(topic_a, wqos, null, 0);
    const desc_b = @as(*dds.dcps.TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription();
    const dr = sub_b.create_datareader(desc_b, rqos, null, 0);

    // Drive unicast SPDP + SEDP until endpoints match.
    var matched = false;
    for (0..80) |_| {
        ops_a.now_ns += 50 * std.time.ns_per_ms;
        ops_b.now_ns += 50 * std.time.ns_per_ms;
        _ = try rt_a.drive(16, 0);
        _ = try rt_b.drive(16, 0);
        var st: dds.DDS.PublicationMatchedStatus = .{};
        if (dw.get_publication_matched_status(&st) == dds.DDS.RETCODE_OK and st.current_count == 1) {
            matched = true;
            break;
        }
    }
    try std.testing.expect(matched);

    // Prepare a 10 KiB fragmented payload (9 fragments at fragment_size=1280).
    var payload: [10 * 1024]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate((i * 41) ^ 0x5A);

    // FORCE PBUF_POOL EXHAUSTION on participant A during initial write (blocks Fragment 1
    // through all initial fragments AND the immediate HEARTBEAT_FRAG!).
    ops_a.free_pbufs = 6; // below min_rx_pbufs=8
    try dds.writeRaw(dw, .alive, @splat(0), &payload);
    try std.testing.expect(tr_a.txStats().tx_rx_reserve_blocks > 0);

    // Advance 1 tick while still starved to ensure initial heartbeat attempts also hit .would_block.
    ops_a.now_ns += 25 * std.time.ns_per_ms;
    ops_b.now_ns += 25 * std.time.ns_per_ms;
    _ = try rt_a.drive(16, 0);
    _ = try rt_b.drive(16, 0);

    // Restore PBUF_POOL headroom: periodic HEARTBEAT / NACK_FRAG must repair ALL fragments!
    ops_a.free_pbufs = 32;
    var received = false;
    for (0..120) |_| {
        ops_a.now_ns += 50 * std.time.ns_per_ms;
        ops_b.now_ns += 50 * std.time.ns_per_ms;
        _ = try rt_a.drive(16, 0);
        _ = try rt_b.drive(16, 0);

        if (dds.takeRaw(dr)) |sample| {
            var owned = sample;
            defer owned.deinit();
            try std.testing.expectEqualSlices(u8, &payload, owned.data);
            received = true;
            break;
        }
    }
    try std.testing.expect(received);

    // Verify bounded service stats were populated and arena high-water is well bounded.
    try std.testing.expect(be_a.backendStats().service_calls > 0);
    try std.testing.expect(be_b.backendStats().rx_slots_serviced > 0);
    try std.testing.expectEqual(@as(u32, 0), arena_a.stats().alloc_failures);
    try std.testing.expectEqual(@as(u32, 0), arena_b.stats().alloc_failures);

    try std.testing.expectEqual(dds.DDS.RETCODE_OK, dp_a.delete_contained_entities());
    try std.testing.expectEqual(dds.DDS.RETCODE_OK, dp_b.delete_contained_entities());
    try std.testing.expectEqual(dds.DDS.RETCODE_OK, fac_a.toDDSFactory().delete_participant(dp_a));
    try std.testing.expectEqual(dds.DDS.RETCODE_OK, fac_b.toDDSFactory().delete_participant(dp_b));
}

test "ProgressBackendAdapter strictly bounds NIC poll and RX drain per service pass" {
    const T = UdpTransportCore(ScriptedOps, .{ .rx_ring_slots = 16, .rx_slot_bytes = 64 });
    const Backend = ProgressBackendAdapter(T, ScriptedOps);

    var bus = ScriptedBus.init(std.testing.allocator, .{ 10, 0, 0, 1 }, .{ 10, 0, 0, 2 });
    defer bus.deinit();

    var ops: ScriptedOps = .{ .bus = &bus, .node_idx = 0, .ip4 = .{ 10, 0, 0, 1 } };
    var tr = T.init(&ops, 7410);
    var be = Backend.init(&tr, &ops, 5); // cap NIC poll at 5 frames per service pass
    be.bindTransportWake();

    const Counter = struct {
        n: u32 = 0,
        fn onRecv(ctx: *anyopaque, _: []const u8, _: Locator, _: Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
        }
    };
    var counter: Counter = .{};
    const loc = Locator.udp4(.{ 0, 0, 0, 0 }, 7410);
    try tr.transport().listen(&loc, .{ .ctx = &counter, .on_receive = Counter.onRecv });

    // Flood 20 packets onto the NIC queue.
    for (0..20) |i| {
        var pkt: ScriptedBus.WirePacket = .{
            .src_ip = .{ 10, 0, 0, 2 },
            .src_port = 7410,
            .dst_ip = .{ 10, 0, 0, 1 },
            .dst_port = 7410,
            .len = 4,
            .data = undefined,
        };
        pkt.data[0] = @intCast(i);
        bus.enqueue(pkt);
    }

    // First service(3): must poll at most 5 frames from NIC and drain at most 3 to handler.
    const pb = be.progressBackend();
    const r1 = pb.service(3);
    try std.testing.expectEqual(@as(u64, 5), be.backendStats().nic_frames_polled);
    try std.testing.expectEqual(@as(u32, 3), r1.serviced);
    try std.testing.expect(r1.more);
    try std.testing.expect(be.hasPendingRx());
    try std.testing.expectEqual(@as(u32, 3), counter.n);

    // Drain remaining 17 packets across bounded passes.
    for (0..10) |_| {
        _ = pb.service(4);
        if (counter.n == 20) break;
    }
    try std.testing.expectEqual(@as(u32, 20), counter.n);
    try std.testing.expect(!be.hasPendingRx());
    tr.transport().close();
}

test "stack_watermark paints and measures high-water mark accurately" {
    var region: [64]u32 = undefined;
    adapter.stack_watermark.paintWords(&region);
    const clean = adapter.stack_watermark.measureWords(&region);
    try std.testing.expectEqual(@as(usize, 0), clean.peak_used_bytes);
    try std.testing.expectEqual(@as(usize, 256), clean.free_margin_bytes);

    // Simulate stack growing downward from index 63 to index 40 (24 words = 96 B).
    region[40] = 0xDEAD_BEEF;
    region[63] = 0x1234_5678;
    const wm = adapter.stack_watermark.measureWords(&region);
    try std.testing.expectEqual(@as(usize, 96), wm.peak_used_bytes);
    try std.testing.expectEqual(@as(usize, 160), wm.free_margin_bytes);
    try std.testing.expectEqual(@as(usize, 256), wm.total_region_bytes);
}

test "cyw43_mcast encodes mcast_list iovar buffer with LE count and packed MACs" {
    const macs = [_][6]u8{
        .{ 0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB }, // mDNS
        .{ 0x01, 0x00, 0x5E, 0x7F, 0x00, 0x01 }, // SPDP 239.255.0.1
    };
    var buf: [adapter.cyw43_mcast.MCAST_LIST_BUF_BYTES]u8 = undefined;
    const enc = try adapter.cyw43_mcast.encodeMcastList(&macs, &buf);
    try std.testing.expectEqual(@as(usize, 64), enc.len);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, enc[0..4], .little));
    try std.testing.expectEqualSlices(u8, &macs[0], enc[4..10]);
    try std.testing.expectEqualSlices(u8, &macs[1], enc[10..16]);
    try std.testing.expectEqual(@as(u8, 0), enc[16]);

    // Exceeding 10 MACs returns TooManyMulticastMacs.
    const too_many: [11][6]u8 = @splat(.{ 0x01, 0x00, 0x5E, 0, 0, 1 });
    try std.testing.expectError(error.TooManyMulticastMacs, adapter.cyw43_mcast.encodeMcastList(&too_many, &buf));
}
