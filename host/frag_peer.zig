//! Linux host peer for Pico 2 W Gate B (multicast SPDP) and Gate C (48 KiB
//! fragmented RTPS round-trip) hardware verification.
//!
//! Usage:
//!   # Gate B (zero-config multicast SPDP):
//!   zig build frag-peer -- --bytes 49152 --count 10
//!   # Gate C (unicast only, matching pinned port 7410):
//!   zig build frag-peer -- --pico-ip <PICO_IP> --no-multicast --bytes 49152 --count 10

const std = @import("std");
const dds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const frag = @import("frag_sample");

const Options = struct {
    pico_ip: []const u8 = "",
    pico_port: u16 = 7410,
    iface: []const u8 = "",
    multicast: bool = true,
    domain_id: u32 = 0,
    payload_bytes: usize = 49152,
    count: u32 = 5,
    timeout_s: u32 = 60,
};

fn parseArgs(it: *std.process.Args.Iterator) Options {
    var opts: Options = .{};
    _ = it.skip();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--pico-ip")) {
            opts.pico_ip = it.next() orelse "";
        } else if (std.mem.eql(u8, arg, "--pico-port")) {
            if (it.next()) |v| opts.pico_port = std.fmt.parseInt(u16, v, 10) catch 7410;
        } else if (std.mem.eql(u8, arg, "--iface")) {
            opts.iface = it.next() orelse "";
        } else if (std.mem.eql(u8, arg, "--no-multicast")) {
            opts.multicast = false;
        } else if (std.mem.eql(u8, arg, "--domain")) {
            if (it.next()) |v| opts.domain_id = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--bytes")) {
            if (it.next()) |v| opts.payload_bytes = @min(49152, std.fmt.parseInt(usize, v, 10) catch 49152);
        } else if (std.mem.eql(u8, arg, "--count")) {
            if (it.next()) |v| opts.count = std.fmt.parseInt(u32, v, 10) catch 5;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            if (it.next()) |v| opts.timeout_s = std.fmt.parseInt(u32, v, 10) catch 60;
        }
    }
    return opts;
}

fn monoNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn sleepNs(io: std.Io, ns: u64) void {
    (std.Io.Clock.Duration{ .raw = .{ .nanoseconds = @intCast(ns) }, .clock = .awake }).sleep(io) catch {};
}

fn fillPattern(buf: []u8, seq: u32) void {
    for (buf, 0..) |*b, i| {
        b.* = @truncate((i * 73) ^ (seq * 19) ^ 0xA5);
    }
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    const opts = parseArgs(&args);

    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var factory = try dds.createFactory();
    defer factory.deinit();

    var peer_buf: [64]u8 = undefined;
    var peers: [1][*:0]const u8 = undefined;

    var cfg: ZZDDS.DomainParticipantConfig = .{};
    cfg.participant.name = "host-gate-c-peer";
    cfg.participant.lease_duration_ms = 5000;
    cfg.participant.announcement_period_ms = 1000;
    cfg.discovery.multicast_enabled = opts.multicast;
    if (opts.pico_ip.len > 0) {
        const peer_s = try std.fmt.bufPrint(peer_buf[0 .. peer_buf.len - 1], "{s}:{d}", .{ opts.pico_ip, opts.pico_port });
        peer_buf[peer_s.len] = 0;
        const peer_z: [:0]const u8 = peer_buf[0..peer_s.len :0];
        peers[0] = peer_z.ptr;
        cfg.discovery.initial_peers = .{
            ._maximum = 1,
            ._length = 1,
            ._buffer = @ptrCast(&peers),
            ._release = false,
        };
    }
    cfg.transport.udp.participant_id = 0;
    cfg.transport.udp.ipv6_enabled = false;
    cfg.transport.shmem.enabled = false;
    cfg.rtps.fragment_size = 1280;
    var iface_buf: [64]u8 = undefined;
    var ifaces: [1][*:0]const u8 = undefined;
    if (opts.iface.len > 0) {
        const is = try std.fmt.bufPrint(iface_buf[0 .. iface_buf.len - 1], "{s}", .{opts.iface});
        iface_buf[is.len] = 0;
        const iz: [:0]const u8 = iface_buf[0..is.len :0];
        ifaces[0] = iz.ptr;
        cfg.transport.udp.interfaces = .{
            ._maximum = 1,
            ._length = 1,
            ._buffer = @ptrCast(&ifaces),
            ._release = false,
        };
    }

    const zfactory = factory.toZZDDSFactory();
    const dp = zfactory.create_participant_ex(opts.domain_id, DDS.DomainParticipantQos{}, null, 0, cfg);
    if (dp.ptr == dds.dcps.NIL_PTR) {
        std.debug.print("FAIL: create_participant_ex failed\n", .{});
        std.process.exit(1);
    }
    defer {
        _ = dp.delete_contained_entities();
        _ = factory.toDDSFactory().delete_participant(dp);
    }

    if (!frag.FragSampleTypeSupport.register(dp, "FragSample", alloc)) {
        std.debug.print("FAIL: FragSampleTypeSupport.register failed\n", .{});
        std.process.exit(1);
    }

    const tx_topic = dp.create_topic("HostToPicoFrag", "FragSample", .{}, null, 0);
    const rx_topic = dp.create_topic("PicoToHostFrag", "FragSample", .{}, null, 0);
    const pub_h = dp.create_publisher(.{}, null, 0);
    const sub_h = dp.create_subscriber(.{}, null, 0);

    var wqos: DDS.DataWriterQos = .{};
    wqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    wqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    wqos.history.depth = 1;

    var rqos: DDS.DataReaderQos = .{};
    rqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    rqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    rqos.history.depth = 1;

    const dw_h = pub_h.create_datawriter(tx_topic, wqos, null, 0);
    const dr_h = sub_h.create_datareader(rx_topic.as_TopicDescription(), rqos, null, 0);
    if (dw_h.ptr == dds.dcps.NIL_PTR or dr_h.ptr == dds.dcps.NIL_PTR) {
        std.debug.print("FAIL: endpoint creation failed\n", .{});
        std.process.exit(1);
    }

    const writer = frag.FragSampleDataWriter.init(dw_h, alloc);
    const reader = frag.FragSampleDataReader.init(dr_h, alloc);

    const tx_sample = try alloc.create(frag.FragSample);
    defer alloc.destroy(tx_sample);
    const rx_sample = try alloc.create(frag.FragSample);
    defer alloc.destroy(rx_sample);

    std.debug.print("Gate B/C host peer waiting for Pico 2 W match (multicast={}, bytes={d}, count={d})...\n", .{
        opts.multicast,
        opts.payload_bytes,
        opts.count,
    });

    const deadline = monoNs(io) + @as(i64, opts.timeout_s) * std.time.ns_per_s;
    while (monoNs(io) < deadline) {
        var pm: DDS.PublicationMatchedStatus = .{};
        var sm: DDS.SubscriptionMatchedStatus = .{};
        _ = dw_h.get_publication_matched_status(&pm);
        _ = dr_h.get_subscription_matched_status(&sm);
        if (pm.current_count > 0 and sm.current_count > 0) break;
        sleepNs(io, 50 * std.time.ns_per_ms);
    }

    var passed: u32 = 0;
    var seq: u32 = 1;
    while (seq <= opts.count and monoNs(io) < deadline) : (seq += 1) {
        tx_sample.* = .{ .id = 1, .seq = seq };
        fillPattern(tx_sample.data.buf[0..opts.payload_bytes], seq);
        tx_sample.data.len = opts.payload_bytes;

        const t0 = monoNs(io);
        try writer.write(tx_sample.*, DDS.HANDLE_NIL);

        const rtt_deadline = @min(deadline, t0 + 10 * std.time.ns_per_s);
        var echoed = false;
        while (monoNs(io) < rtt_deadline) {
            var info: DDS.SampleInfo = .{};
            if (try reader.take_next_sample(rx_sample, &info)) {
                if (info.valid_data and rx_sample.seq == seq) {
                    if (rx_sample.data.len != opts.payload_bytes or
                        !std.mem.eql(u8, rx_sample.data.slice(), tx_sample.data.slice()))
                    {
                        std.debug.print("FAIL: payload mismatch on seq={d} (got {d} B)\n", .{ seq, rx_sample.data.len });
                        std.process.exit(1);
                    }
                    const rtt_ms = @divTrunc(monoNs(io) - t0, std.time.ns_per_ms);
                    std.debug.print("ROUNDTRIP OK seq={d}/{d} bytes={d} rtt={d}ms\n", .{
                        seq,
                        opts.count,
                        opts.payload_bytes,
                        rtt_ms,
                    });
                    passed += 1;
                    echoed = true;
                    break;
                }
            }
            sleepNs(io, 10 * std.time.ns_per_ms);
        }
        if (!echoed) {
            std.debug.print("FAIL: timed out waiting for echo of seq={d}\n", .{seq});
            std.process.exit(1);
        }
    }

    if (passed == opts.count) {
        std.debug.print("GATE C PASS: {d}/{d} round-trips of {d} B verified byte-for-byte\n", .{
            passed,
            opts.count,
            opts.payload_bytes,
        });
        return;
    }
    std.debug.print("FAIL: only {d}/{d} round-trips completed\n", .{ passed, opts.count });
    std.process.exit(1);
}
