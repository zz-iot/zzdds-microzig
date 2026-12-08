//! Pico 2 W Gate B / Gate C firmware:
//! - Bidirectional 48 KiB fragmented RTPS round-trip (`fragment_size = 1280`,
//!   `RELIABLE`, `max_blocking_time = 0`, `KEEP_LAST(1)`, `reassembly_max_bytes = 64 KiB`).
//! - Optional SPDP multicast (`239.255.0.1:7400`) via L3 IGMP + L2 CYW43 `mcast_list`.
//! - Non-blocking Wi-Fi disconnect/rejoin recovery with multicast L2/L3 refresh and
//!   `LocatorChangeHandler` live IP-change notification.
//! - Cortex-M33 stack watermarking, reclaiming-allocator high-water, lwIP `PBUF_POOL`
//!   high-water, and inter-`drive()` latency reporting over USB CDC (`zzdds-pico2-rtps-frag`).

const std = @import("std");
const microzig = @import("microzig");
const net = @import("net");
const config = @import("wifi_config");
const gate_options = @import("gate_options");
const console = @import("usb_report.zig");
const adapter = @import("zzdds_microzig");
const dds = @import("zzdds");
const zidl_cdr = @import("zidl_cdr");
const frag = @import("frag_sample");
const time = microzig.hal.time;

pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;
pub const usb_serial = "zzdds-pico2-rtps-frag";

comptime {
    _ = microzig.export_startup();
    adapter.pico_platform.exportLwipSyms();
}

const TransportCfg: adapter.TransportConfig = .{
    .max_ports = 4,
    .max_handlers_per_port = 8,
    .rx_ring_slots = 8,
    .rx_slot_bytes = 1500,
    .max_udp_payload = 1472,
    .pbuf_payload_bytes = 1472,
    .min_rx_pbufs = 8,
    .chained_mode = .drop,
    .max_multicast_groups = 4,
    .multicast_capable = gate_options.multicast,
};

const LwipTransport = adapter.LwipUdpTransport(TransportCfg);
const ProgressBackend = adapter.MicroZigProgressBackend(TransportCfg);

// Static reclaiming arena + static transport + static raw echo buffer (ZERO
// 48 KiB struct copies on the Cortex-M33 stack!).
var arena_storage: [240 * 1024]u8 align(16) = undefined;
var free_list: adapter.BoundedFreeList = undefined;
var udp_transport: LwipTransport = undefined;
var echo_payload_buf: [49152]u8 = undefined;

fn computeU32KeyHashFromCdr(_: *anyopaque, payload: []const u8) [16]u8 {
    var kh: [16]u8 = @splat(0);
    var r = zidl_cdr.CdrReader.init(payload) catch return kh;
    const key = r.readU32() catch return kh;
    std.mem.writeInt(u32, kh[0..4], key, .big);
    return kh;
}

fn writeFragLoaned(dw: dds.DDS.DataWriter, id: u32, seq: u32, payload: []const u8) !void {
    const fast: zidl_cdr.FastSet = .{ .xcdr2_le = true };
    const total_len: usize = 4 + 4 + 4 + 4 + payload.len; // XCDR2 encap + id + seq + len + octets
    var loan = try dds.loanRaw(dw, total_len);
    var w = zidl_cdr.WriterFor(fast, .xcdr2, .little, .fixed).initFixed(loan.data[0..total_len], .xcdr2, .little);
    w.writeEncapHeader() catch |err| {
        dds.returnLoanRaw(dw, &loan);
        return err;
    };
    w.writeU32(id) catch |err| {
        dds.returnLoanRaw(dw, &loan);
        return err;
    };
    w.writeU32(seq) catch |err| {
        dds.returnLoanRaw(dw, &loan);
        return err;
    };
    w.writeU32(@intCast(payload.len)) catch |err| {
        dds.returnLoanRaw(dw, &loan);
        return err;
    };
    w.writePrimitiveArray(u8, payload) catch |err| {
        dds.returnLoanRaw(dw, &loan);
        return err;
    };
    var key_hash: [16]u8 = @splat(0);
    std.mem.writeInt(u32, key_hash[0..4], id, .big);
    try dds.publishLoanRaw(dw, &loan, w.len, .alive, key_hash);
}

pub fn main() void {
    adapter.stack_watermark.paint(512);
    console.init();
    run() catch |err| {
        while (true) {
            console.poll();
            console.emit("GateC FAIL {s}", .{@errorName(err)});
            for (0..1000) |_| {
                console.poll();
                time.sleep_ms(1);
            }
        }
    };
}

fn run() !void {
    free_list = adapter.BoundedFreeList.init(&arena_storage);
    const alloc = free_list.allocator();
    adapter.pico_platform.configureZzdds(alloc);

    var driver: microzig.hal.drivers.WiFi = .{};
    const wifi = try driver.init(.{});

    var join_attempt: u32 = 0;
    while (true) {
        join_attempt += 1;
        var opt = config.join_opt;
        opt.preserve_auto_reconnect = join_attempt > 1;
        var join = wifi.join(config.ssid, config.password, opt) catch |err| {
            console.emit("GateC join start err={s} (attempt {d})", .{ @errorName(err), join_attempt });
            for (0..1500) |_| {
                console.poll();
                time.sleep_ms(1);
            }
            continue;
        };
        var ok = true;
        while (true) {
            const still = join.poll() catch |err| {
                console.emit("GateC join poll err={s} (attempt {d})", .{ @errorName(err), join_attempt });
                ok = false;
                break;
            };
            if (!still) break;
            console.poll();
            time.sleep_ms(10);
        }
        if (ok) break;
        for (0..1500) |_| {
            console.poll();
            time.sleep_ms(1);
        }
    }

    var nic: net.Interface = .{ .link = wifi.link() };
    try nic.init(wifi.mac, try config.nic_options());

    var wait_report_us: u64 = 0;
    while (!nic.ready()) {
        console.poll();
        _ = nic.pollMax(6) catch {};
        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= wait_report_us) {
            wait_report_us = now_us + std.time.us_per_s;
            console.emit("GateC waiting for Wi-Fi/DHCP...", .{});
        }
        time.sleep_ms(2);
    }

    var lwip_ops = try adapter.LwipOps.init(&nic);
    defer lwip_ops.deinit();

    var mcast_hook = adapter.Cyw43McastHook.init(wifi);
    if (gate_options.multicast) {
        lwip_ops.setMacFilterHook(&mcast_hook, adapter.Cyw43McastHook.setMacFilter);
    }

    var dds_cfg = dds.config.Config.constrainedDefaults();
    dds_cfg.participant.name = "pico2w-gate-c";
    dds_cfg.participant.lease_duration_ms = 5000;
    dds_cfg.participant.announcement_period_ms = 1000;
    dds_cfg.discovery.multicast_enabled = gate_options.multicast;
    dds_cfg.rtps.fragment_size = 1280;
    // Separate Gate C bidirectional profile: >= 64 KiB reassembly to receive 48 KiB frames.
    dds_cfg.rtps.reassembly_max_samples = 2;
    dds_cfg.rtps.reassembly_max_bytes = 64 * 1024;

    var peer_buf: [32]u8 = undefined;
    var peer_list: [1][]const u8 = undefined;
    if (gate_options.peer_ip.len > 0) {
        const peer_str = try std.fmt.bufPrint(&peer_buf, "{s}:{d}", .{
            gate_options.peer_ip,
            gate_options.peer_port,
        });
        peer_list[0] = peer_str;
        dds_cfg.discovery.initial_peers = &peer_list;
    }

    const domain_id = gate_options.domain_id;
    const meta_port = dds.config.metatrafficUnicastPort(&dds_cfg.transport.udp, domain_id, 0);
    udp_transport = LwipTransport.init(&lwip_ops, meta_port);
    defer udp_transport.transport().close();

    var progress = ProgressBackend.init(&udp_transport, &lwip_ops, 6);
    progress.bindTransportWake();

    var rt = dds.runtime.Runtime.init(
        adapter.pico_platform.monotonicClock(),
        progress.progressBackend(),
        .{ .mode = .manual },
    );
    defer rt.deinit();
    defer rt.releaseOwner();

    const discovery = try dds.combined_discovery.SpdpSedpDiscovery.init(
        alloc,
        udp_transport.transport(),
        domain_id,
        dds_cfg.participant.announcement_period_ms,
    );
    defer discovery.deinit();

    const factory = try dds.dcps.DomainParticipantFactoryImpl.init(
        alloc,
        udp_transport.transport(),
        discovery.toDiscovery(),
        .{},
        .spec_random,
        .{},
    );
    defer factory.deinit();
    try factory.selectRuntime(&rt);

    const dp_impl = factory.createParticipantWithConfigOwned(domain_id, &.{}, null, 0, dds_cfg, null) orelse
        return error.ParticipantCreationFailed;
    const dp = dp_impl.toDDSParticipant();
    defer {
        _ = dp.delete_contained_entities();
        _ = factory.toDDSFactory().delete_participant(dp);
    }

    if (!dds.registerTypeSupport(dp, "FragSample", .{
        .ctx = @ptrCast(&free_list),
        .compute_key_hash = computeU32KeyHashFromCdr,
        .compute_key_hash_key_only = computeU32KeyHashFromCdr,
        .has_key = true,
    })) {
        return error.TypeSupportRegistrationFailed;
    }

    const tx_topic = dp.create_topic("PicoToHostFrag", "FragSample", .{}, null, 0);
    const rx_topic = dp.create_topic("HostToPicoFrag", "FragSample", .{}, null, 0);
    if (tx_topic.ptr == dds.dcps.nil_topic.ptr or rx_topic.ptr == dds.dcps.nil_topic.ptr) {
        return error.TopicCreationFailed;
    }

    const pub_h = dp.create_publisher(.{}, null, 0);
    const sub_h = dp.create_subscriber(.{}, null, 0);

    var wqos: dds.DDS.DataWriterQos = .{};
    wqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    wqos.reliability.max_blocking_time = .{ .sec = 0, .nanosec = 0 };
    wqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    wqos.history.depth = 1;
    wqos.resource_limits.max_samples = 2;
    wqos.resource_limits.max_instances = 1;

    var rqos: dds.DDS.DataReaderQos = .{};
    rqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    rqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    rqos.history.depth = 1;

    const dw_h = pub_h.create_datawriter(tx_topic, wqos, null, 0);
    const rx_desc = @as(*dds.dcps.TopicImpl, @ptrCast(@alignCast(rx_topic.ptr))).toTopicDescription();
    const dr_h = sub_h.create_datareader(rx_desc, rqos, null, 0);
    if (dw_h.ptr == dds.dcps.nil_datawriter.ptr or dr_h.ptr == dds.dcps.nil_datareader.ptr) {
        return error.EndpointCreationFailed;
    }

    var rx_total: u32 = 0;
    var tx_total: u32 = 0;
    var echo_err: u32 = 0;
    var last_bytes: usize = 0;
    var rejoins: u32 = 0;
    var was_ready: bool = true;
    var active_rejoin: ?@TypeOf(wifi.join(config.ssid, config.password, config.join_opt) catch unreachable) = null;
    var next_rejoin_try_us: u64 = 0;
    var next_report_us: u64 = time.get_time_since_boot().to_us() + std.time.us_per_s;

    while (true) {
        console.poll();

        // Nonblocking Wi-Fi rejoin monitor for Gate B link-drop/rejoin tests.
        const now_loop_us = time.get_time_since_boot().to_us();
        if (active_rejoin) |*poller| {
            const still = poller.poll() catch blk: {
                active_rejoin = null;
                next_rejoin_try_us = now_loop_us + 2 * std.time.us_per_s;
                break :blk true;
            };
            if (!still) {
                active_rejoin = null;
                rejoins +%= 1;
            }
        } else if (!nic.ready()) {
            if (was_ready) {
                was_ready = false;
                next_rejoin_try_us = now_loop_us + 1 * std.time.us_per_s;
            }
            if (now_loop_us >= next_rejoin_try_us) {
                var opt = config.join_opt;
                opt.preserve_auto_reconnect = true;
                active_rejoin = wifi.join(config.ssid, config.password, opt) catch null;
                next_rejoin_try_us = now_loop_us + 3 * std.time.us_per_s;
            }
        } else if (!was_ready) {
            was_ready = true;
            if (gate_options.multicast) {
                udp_transport.refreshMulticastAfterRejoin() catch {};
            }
            _ = udp_transport.checkLocatorChange();
        }

        _ = rt.drive(16, 0) catch {};

        // Zero-stack-copy receive and echo of 48 KiB FragSample directly via CDR + loanRaw.
        if (dds.takeRaw(dr_h)) |raw_sample| {
            var owned = raw_sample;
            defer owned.deinit();
            if (owned.info.valid_data) {
                var cdr_r = zidl_cdr.CdrReader.init(owned.data) catch null;
                if (cdr_r) |*r| {
                    const id = r.readU32() catch 0;
                    const seq = r.readU32() catch 0;
                    const n = r.readU32() catch 0;
                    if (n <= echo_payload_buf.len) {
                        if (r.readPrimitiveArray(u8, echo_payload_buf[0..n])) |_| {
                            rx_total +%= 1;
                            last_bytes = n;
                            writeFragLoaned(dw_h, id, seq, echo_payload_buf[0..n]) catch {
                                echo_err +%= 1;
                            };
                            tx_total +%= 1;
                        } else |_| {
                            echo_err +%= 1;
                        }
                    } else {
                        echo_err +%= 1;
                    }
                } else {
                    echo_err +%= 1;
                }
            }
        }

        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= next_report_us) {
            next_report_us = now_us + std.time.us_per_s;

            var pm: dds.DDS.PublicationMatchedStatus = .{};
            _ = dw_h.get_publication_matched_status(&pm);
            var sm: dds.DDS.SubscriptionMatchedStatus = .{};
            _ = dr_h.get_subscription_matched_status(&sm);

            const ip = lwip_ops.localIp4() orelse [4]u8{ 0, 0, 0, 0 };
            const astat = free_list.stats();
            const rstat = udp_transport.rxStats();
            const tstat = udp_transport.txStats();
            const bstat = progress.backendStats();
            const stk = adapter.stack_watermark.measure();

            console.emit(
                "GateC ip={d}.{d}.{d}.{d} mc={} m={d}/{d} rx={d} tx={d} len={d} err={d} mem={d}/{d} stk={d} pbuf={d} hw={d} wb={d} ld={d} rj={d} gap={d}us",
                .{
                    ip[0],
                    ip[1],
                    ip[2],
                    ip[3],
                    @intFromBool(gate_options.multicast),
                    pm.current_count,
                    sm.current_count,
                    rx_total,
                    tx_total,
                    last_bytes,
                    echo_err,
                    astat.live_bytes,
                    astat.high_water_bytes,
                    stk.peak_used_bytes,
                    lwip_ops.pbufPoolMax(),
                    rstat.rx_ring_high_water,
                    tstat.tx_would_block,
                    tstat.tx_link_down_errors,
                    rejoins,
                    bstat.max_service_gap_us,
                },
            );
        }

        if (!progress.hasPendingRx()) {
            time.sleep_ms(1);
        }
    }
}
