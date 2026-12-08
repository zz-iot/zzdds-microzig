//! Linux host peer for Pico 2 W Gate A unicast RTPS interop verification.
//!
//! Runs with `discovery.multicast_enabled = false` and pinned `participant_id = 0`
//! (`7410`/`7411`), matching Spec 2 (`mcu-adapter.md#unicast-only-spdp-bring-up-gate-a`).
//!
//! Usage:
//!   zig build unicast-peer -- --pico-ip <PICO_LAN_IP> [--domain 0] [--count 5] [--timeout 30]

const std = @import("std");
const dds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const sample = @import("probe_sample");

const Options = struct {
    pico_ip: []const u8 = "",
    pico_port: u16 = 7410,
    iface: []const u8 = "",
    trace: bool = false,
    domain_id: u32 = 0,
    target_count: u32 = 5,
    timeout_s: u32 = 30,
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
        } else if (std.mem.eql(u8, arg, "--trace")) {
            opts.trace = true;
        } else if (std.mem.eql(u8, arg, "--domain")) {
            if (it.next()) |v| opts.domain_id = std.fmt.parseInt(u32, v, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--count")) {
            if (it.next()) |v| opts.target_count = std.fmt.parseInt(u32, v, 10) catch 5;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            if (it.next()) |v| opts.timeout_s = std.fmt.parseInt(u32, v, 10) catch 30;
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

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    const opts = parseArgs(&args);
    if (opts.pico_ip.len == 0) {
        std.debug.print("Usage: unicast_peer --pico-ip <PICO_LAN_IP> [--pico-port 7410] [--domain 0] [--count 5] [--timeout 30]\n", .{});
        std.process.exit(2);
    }

    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    var factory = try dds.createFactory();
    defer factory.deinit();

    var peer_buf: [64]u8 = undefined;
    const peer_s = try std.fmt.bufPrint(peer_buf[0 .. peer_buf.len - 1], "{s}:{d}", .{ opts.pico_ip, opts.pico_port });
    peer_buf[peer_s.len] = 0;
    const peer_z: [:0]const u8 = peer_buf[0..peer_s.len :0];
    var peers = [_][*:0]const u8{peer_z.ptr};

    var cfg: ZZDDS.DomainParticipantConfig = .{};
    cfg.participant.name = "host-gate-a-peer";
    cfg.participant.lease_duration_ms = 5000;
    cfg.participant.announcement_period_ms = 1000;
    cfg.discovery.multicast_enabled = false;
    cfg.discovery.initial_peers = .{
        ._maximum = 1,
        ._length = 1,
        ._buffer = @ptrCast(&peers),
        ._release = false,
    };
    cfg.transport.udp.participant_id = 0;
    cfg.transport.udp.ipv6_enabled = false;
    cfg.transport.shmem.enabled = false;
    if (opts.trace) cfg.trace.sink = "stderr";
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

    if (!sample.ProbeSampleTypeSupport.register(dp, "ProbeSample", alloc)) {
        std.debug.print("FAIL: ProbeSampleTypeSupport.register failed\n", .{});
        std.process.exit(1);
    }

    const rx_topic = dp.create_topic("PicoToHost", "ProbeSample", .{}, null, 0);
    const tx_topic = dp.create_topic("HostToPico", "ProbeSample", .{}, null, 0);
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

    const writer = sample.ProbeSampleDataWriter.init(dw_h, alloc);
    const reader = sample.ProbeSampleDataReader.init(dr_h, alloc);

    std.debug.print("Gate A host peer listening on domain {d} (unicast only, peer={s})...\n", .{ opts.domain_id, peer_z });

    const deadline = monoNs(io) + @as(i64, opts.timeout_s) * std.time.ns_per_s;
    var rx_count: u32 = 0;
    var tx_count: u32 = 0;
    var next_tx_ns: i64 = 0;

    while (monoNs(io) < deadline) {
        var pm: DDS.PublicationMatchedStatus = .{};
        _ = dw_h.get_publication_matched_status(&pm);
        var sm: DDS.SubscriptionMatchedStatus = .{};
        _ = dr_h.get_subscription_matched_status(&sm);

        var incoming: sample.ProbeSample = .{};
        var info: DDS.SampleInfo = .{};
        if (try reader.take_next_sample(&incoming, &info)) {
            if (info.valid_data) {
                rx_count += 1;
                std.debug.print("RX PicoToHost: id={d} count={d} ({d}/{d})\n", .{
                    incoming.id,
                    incoming.count,
                    rx_count,
                    opts.target_count,
                });
            }
        }

        const now = monoNs(io);
        if (pm.current_count > 0 and tx_count < opts.target_count and now >= next_tx_ns) {
            tx_count += 1;
            try writer.write(.{ .id = 2, .count = tx_count }, DDS.HANDLE_NIL);
            std.debug.print("TX HostToPico: id=2 count={d} ({d}/{d})\n", .{
                tx_count,
                tx_count,
                opts.target_count,
            });
            next_tx_ns = now + 500 * std.time.ns_per_ms;
        }

        if (rx_count >= opts.target_count and tx_count >= opts.target_count) {
            // Brief settle so the Pico receives the final ACK/sample cleanly.
            sleepNs(io, 300 * std.time.ns_per_ms);
            std.debug.print("GATE A PASS: exchanged {d} samples each way with Pico 2 W ({s})\n", .{
                opts.target_count,
                peer_z,
            });
            return;
        }
        sleepNs(io, 20 * std.time.ns_per_ms);
    }

    var iq_w: DDS.OfferedIncompatibleQosStatus = .{};
    var iq_r: DDS.RequestedIncompatibleQosStatus = .{};
    _ = dw_h.get_offered_incompatible_qos_status(&iq_w);
    _ = dr_h.get_requested_incompatible_qos_status(&iq_r);
    std.debug.print("FAIL: Gate A timed out (rx={d}/{d}, tx={d}/{d}, incompat_w={d}/{d}, incompat_r={d}/{d})\n", .{
        rx_count,
        opts.target_count,
        tx_count,
        opts.target_count,
        iq_w.total_count,
        iq_w.last_policy_id,
        iq_r.total_count,
        iq_r.last_policy_id,
    });
    std.process.exit(1);
}
