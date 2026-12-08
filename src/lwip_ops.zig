//! Concrete MicroZig + lwIP backend operations for `UdpTransportCore` and
//! `ProgressBackendAdapter`.
//!
//! Enforces at comptime that lwIP pool statistics (`LWIP_STATS`, `MEMP_STATS`,
//! `PBUF_STATS`) are enabled so `freePbufs()` observes global `PBUF_POOL`
//! occupancy (RX, ARP, DHCP, ICMP, and DDS TX) rather than a local counter.

const std = @import("std");
const microzig = @import("microzig");
const net = @import("net");
const lwip = net.lwip;
const dds = @import("zzdds");
const IoVec = dds.transport.IoVec;

const udp_transport = @import("udp_transport.zig");
const SendStatus = udp_transport.SendStatus;
const RecvSegmentCallback = udp_transport.RecvSegmentCallback;

comptime {
    if (lwip.LWIP_STATS == 0 or lwip.MEMP_STATS == 0 or lwip.PBUF_STATS == 0) {
        @compileError("zzdds-microzig requires LWIP_STATS=1, MEMP_STATS=1, and PBUF_STATS=1 in lwipopts.h for PBUF_POOL RX reserve enforcement");
    }
}

pub const MacFilterFn = *const fn (ctx: *anyopaque, macs: []const [6]u8) anyerror!void;

pub const LwipOps = struct {
    const Self = @This();

    pub const max_sockets: usize = 6;

    pub const SocketSlot = struct {
        in_use: bool = false,
        pcb: ?*lwip.udp_pcb = null,
        port_slot: u8 = 0,
        cb: ?RecvSegmentCallback = null,
        cb_ctx: ?*anyopaque = null,
    };

    pub const SocketHandle = usize;

    nic: *net.Interface,
    tx_pcb: ?*lwip.udp_pcb = null,
    sockets: [max_sockets]SocketSlot = @splat(.{}),
    mac_filter_ctx: ?*anyopaque = null,
    mac_filter_fn: ?MacFilterFn = null,

    pub fn init(nic: *net.Interface) !Self {
        const pcb: *lwip.udp_pcb = lwip.udp_new() orelse return error.OutOfMemory;
        lwip.udp_bind_netif(pcb, &nic.netif);
        pcb.ttl = 64;
        return .{
            .nic = nic,
            .tx_pcb = pcb,
        };
    }

    pub fn deinit(self: *Self) void {
        for (&self.sockets) |*s| {
            if (s.in_use) {
                if (s.pcb) |pcb| lwip.udp_remove(pcb);
                s.* = .{};
            }
        }
        if (self.tx_pcb) |pcb| {
            lwip.udp_remove(pcb);
            self.tx_pcb = null;
        }
    }

    pub fn setMacFilterHook(self: *Self, ctx: *anyopaque, filter_fn: MacFilterFn) void {
        self.mac_filter_ctx = ctx;
        self.mac_filter_fn = filter_fn;
    }

    pub fn isReady(self: *const Self) bool {
        const netif = &self.nic.netif;
        return (netif.flags & lwip.NETIF_FLAG_UP > 0) and
            (netif.flags & lwip.NETIF_FLAG_LINK_UP > 0) and
            (netif.ip_addr.u_addr.ip4.addr != 0);
    }

    pub fn localIp4(self: *const Self) ?[4]u8 {
        const raw = self.nic.netif.ip_addr.u_addr.ip4.addr;
        if (raw == 0) return null;
        return @bitCast(raw);
    }

    pub fn freePbufs(self: *const Self) usize {
        _ = self;
        const pool = lwip.lwip_stats.memp[lwip.MEMP_PBUF_POOL].*;
        if (pool.used >= pool.avail) return 0;
        return @intCast(pool.avail - pool.used);
    }

    pub fn pbufPoolUsed(self: *const Self) usize {
        _ = self;
        return @intCast(lwip.lwip_stats.memp[lwip.MEMP_PBUF_POOL].*.used);
    }

    pub fn pbufPoolMax(self: *const Self) usize {
        _ = self;
        return @intCast(lwip.lwip_stats.memp[lwip.MEMP_PBUF_POOL].*.max);
    }

    pub fn pollMax(self: *Self, max_frames: usize) !usize {
        return self.nic.pollMax(max_frames);
    }

    pub fn nowNs(self: *const Self) i64 {
        _ = self;
        return @as(i64, @intCast(microzig.hal.time.get_time_since_boot().to_us())) * 1000;
    }

    pub fn sleepShortUs(self: *const Self, us: u64) void {
        _ = self;
        if (us == 0) return;
        microzig.hal.time.sleep_us(us);
    }

    pub fn openSocket(
        self: *Self,
        port: u16,
        port_slot: u8,
        cb: RecvSegmentCallback,
        cb_ctx: *anyopaque,
    ) !SocketHandle {
        for (&self.sockets, 0..) |*slot, idx| {
            if (!slot.in_use) {
                const pcb: *lwip.udp_pcb = lwip.udp_new() orelse return error.OutOfMemory;
                errdefer lwip.udp_remove(pcb);
                lwip.udp_bind_netif(pcb, &self.nic.netif);
                pcb.ttl = 64;
                if (lwip.udp_bind(pcb, lwip.IP_ADDR_ANY, port) != lwip.ERR_OK) {
                    return error.BindFailed;
                }
                slot.* = .{
                    .in_use = true,
                    .pcb = pcb,
                    .port_slot = port_slot,
                    .cb = cb,
                    .cb_ctx = cb_ctx,
                };
                lwip.udp_recv(pcb, cOnRecv, slot);
                return idx;
            }
        }
        return error.OutOfMemory;
    }

    pub fn closeSocket(self: *Self, handle: SocketHandle) void {
        if (handle >= max_sockets) return;
        const slot = &self.sockets[handle];
        if (!slot.in_use) return;
        if (slot.pcb) |pcb| {
            lwip.udp_recv(pcb, null, null);
            lwip.udp_remove(pcb);
        }
        slot.* = .{};
    }

    pub fn sendGather(
        self: *Self,
        socket_override: ?SocketHandle,
        dst_ip: [4]u8,
        dst_port: u16,
        iovecs: []const IoVec,
        total_len: usize,
    ) SendStatus {
        const pcb: *lwip.udp_pcb = if (socket_override) |h| blk: {
            if (h >= max_sockets or !self.sockets[h].in_use) return .other_error;
            break :blk self.sockets[h].pcb orelse return .other_error;
        } else (self.tx_pcb orelse return .other_error);

        const pbuf: *lwip.pbuf = lwip.pbuf_alloc(
            lwip.PBUF_TRANSPORT,
            @intCast(total_len),
            lwip.PBUF_POOL,
        ) orelse return .would_block;
        defer _ = lwip.pbuf_free(pbuf);

        var offset: u16 = 0;
        for (iovecs) |iov| {
            if (iov.len == 0) continue;
            if (lwip.pbuf_take_at(pbuf, iov.base, @intCast(iov.len), offset) != lwip.ERR_OK) {
                return .would_block;
            }
            offset += @intCast(iov.len);
        }

        var addr: lwip.ip_addr_t = std.mem.zeroes(lwip.ip_addr_t);
        addr.type = lwip.IPADDR_TYPE_V4;
        addr.u_addr.ip4.addr = @bitCast(dst_ip);

        const rc = lwip.udp_sendto(pcb, pbuf, &addr, dst_port);
        return switch (rc) {
            lwip.ERR_OK => .completed,
            lwip.ERR_MEM, lwip.ERR_BUF, lwip.ERR_WOULDBLOCK => .would_block,
            lwip.ERR_IF, lwip.ERR_RTE => .link_down,
            else => .other_error,
        };
    }

    pub fn igmpJoin(self: *Self, ip4: [4]u8) !void {
        var group: lwip.ip4_addr_t = .{ .addr = @bitCast(ip4) };
        const rc = lwip.igmp_joingroup_netif(&self.nic.netif, &group);
        if (rc != lwip.ERR_OK) return error.IgmpJoinFailed;
    }

    pub fn igmpLeave(self: *Self, ip4: [4]u8) void {
        var group: lwip.ip4_addr_t = .{ .addr = @bitCast(ip4) };
        _ = lwip.igmp_leavegroup_netif(&self.nic.netif, &group);
    }

    pub fn igmpRefresh(self: *Self, _: [4]u8) void {
        lwip.igmp_report_groups(&self.nic.netif);
    }

    pub fn setMacFilter(self: *Self, macs: []const [6]u8) !void {
        if (self.mac_filter_fn) |f| {
            try f(self.mac_filter_ctx.?, macs);
        }
    }

    fn cOnRecv(
        ptr: ?*anyopaque,
        _: [*c]lwip.udp_pcb,
        pbuf_c: [*c]lwip.pbuf,
        addr_c: [*c]const lwip.ip_addr_t,
        port: u16,
    ) callconv(.c) void {
        defer _ = lwip.pbuf_free(pbuf_c);
        const slot: *SocketSlot = @ptrCast(@alignCast(ptr orelse return));
        if (!slot.in_use) return;
        const cb = slot.cb orelse return;
        const cb_ctx = slot.cb_ctx orelse return;

        // Ignore IPv6 packets on IPv4-only MCU transport.
        const addr: lwip.ip_addr_t = addr_c[0];
        if (addr.type != lwip.IPADDR_TYPE_V4) return;
        const src_ip: [4]u8 = @bitCast(addr.u_addr.ip4.addr);

        var pbuf: *lwip.pbuf = pbuf_c;
        while (true) {
            const last_fragment = pbuf.next == null;
            const seg = @as([*]const u8, @ptrCast(pbuf.payload.?))[0..pbuf.len];
            cb(cb_ctx, slot.port_slot, src_ip, port, seg, last_fragment);
            if (last_fragment) break;
            pbuf = pbuf.next;
        }
    }
};
