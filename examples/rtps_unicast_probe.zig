//! Pico 2 W Gate A firmware: native unicast RTPS (SPDP + SEDP + bidirectional
//! typed `ProbeSample` pub/sub) over MicroZig + lwIP + CYW43439 Wi-Fi.
//!
//! Build:
//!   zig build -Drelease -Drtps-unicast=true \
//!       -Dwifi-config=/abs/path/to/secrets.zig \
//!       -Dpeer-ip=<HOST_LAN_IP>
//!
//! Connects to Wi-Fi, waits for IPv4 readiness, starts a single constrained
//! `zzdds` participant with `multicast_enabled = false`, publishes `ProbeSample`
//! on `PicoToHost` at 1 Hz when matched, receives `ProbeSample` on `HostToPico`,
//! and emits 1 Hz diagnostics over USB CDC (`zzdds-pico2-rtps-unicast`).

const std = @import("std");
const microzig = @import("microzig");
const net = @import("net");
const config = @import("wifi_config");
const gate_options = @import("gate_options");
const console = @import("usb_report.zig");
const adapter = @import("zzdds_microzig");
const dds = @import("zzdds");
const sample = @import("probe_sample");
const time = microzig.hal.time;

pub const std_options = microzig.std_options(.{});
pub const panic = microzig.panic;
pub const usb_serial = "zzdds-pico2-rtps-unicast";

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
    .multicast_capable = false,
};

const LwipTransport = adapter.LwipUdpTransport(TransportCfg);
const ProgressBackend = adapter.MicroZigProgressBackend(TransportCfg);

// Static reclaiming arena and static transport (keeps ~12 KiB RX ring off the stack).
var arena_storage: [160 * 1024]u8 align(16) = undefined;
var free_list: adapter.BoundedFreeList = undefined;
var udp_transport: LwipTransport = undefined;

pub fn main() void {
    console.init();
    run() catch |err| {
        while (true) {
            console.poll();
            console.emit("GateA FAIL {s}", .{@errorName(err)});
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

    // Step 1: Install freestanding platform hooks (monotonic clock, TRNG entropy,
    // listener-identity allocator).
    adapter.pico_platform.configureZzdds(alloc);

    // Bring up CYW43439 Wi-Fi and lwIP interface.
    var driver: microzig.hal.drivers.WiFi = .{};
    const wifi = try driver.init(.{});
    var join = try wifi.join(config.ssid, config.password, config.join_opt);
    while (try join.poll()) {
        console.poll();
        time.sleep_ms(10);
    }

    var nic: net.Interface = .{ .link = wifi.link() };
    try nic.init(wifi.mac, try config.nic_options());

    // Wait until link + IPv4 address are ready before starting SPDP.
    var wait_report_us: u64 = 0;
    while (!nic.ready()) {
        console.poll();
        _ = nic.pollMax(6) catch {};
        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= wait_report_us) {
            wait_report_us = now_us + std.time.us_per_s;
            console.emit("GateA waiting for Wi-Fi/DHCP...", .{});
        }
        time.sleep_ms(2);
    }

    // Step 2: Construct LwipOps + LwipUdpTransport + MicroZigProgressBackend.
    var lwip_ops = try adapter.LwipOps.init(&nic);
    defer lwip_ops.deinit();

    var dds_cfg = dds.config.Config.constrainedDefaults();
    dds_cfg.participant.name = "pico2w-gate-a";
    dds_cfg.participant.lease_duration_ms = 5000;
    dds_cfg.participant.announcement_period_ms = 1000;
    dds_cfg.discovery.multicast_enabled = false;
    dds_cfg.rtps.fragment_size = 1280;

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

    // Step 3: Construct manual Runtime.
    var rt = dds.runtime.Runtime.init(
        adapter.pico_platform.monotonicClock(),
        progress.progressBackend(),
        .{ .mode = .manual },
    );
    defer rt.deinit();
    defer rt.releaseOwner();

    // Step 4: Construct SpdpSedpDiscovery.
    const discovery = try dds.combined_discovery.SpdpSedpDiscovery.init(
        alloc,
        udp_transport.transport(),
        domain_id,
        dds_cfg.participant.announcement_period_ms,
    );
    defer discovery.deinit();

    // Step 5 & 6: Construct Factory, select manual Runtime, create Participant.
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

    if (!sample.ProbeSampleTypeSupport.register(dp, "ProbeSample", alloc)) {
        return error.TypeSupportRegistrationFailed;
    }

    const tx_topic = dp.create_topic("PicoToHost", "ProbeSample", .{}, null, 0);
    const rx_topic = dp.create_topic("HostToPico", "ProbeSample", .{}, null, 0);
    if (tx_topic.ptr == dds.dcps.nil_topic.ptr or rx_topic.ptr == dds.dcps.nil_topic.ptr) {
        return error.TopicCreationFailed;
    }

    const pub_h = dp.create_publisher(.{}, null, 0);
    const sub_h = dp.create_subscriber(.{}, null, 0);
    if (pub_h.ptr == dds.dcps.nil_publisher.ptr or sub_h.ptr == dds.dcps.nil_subscriber.ptr) {
        return error.PubSubCreationFailed;
    }

    var wqos: dds.DDS.DataWriterQos = .{};
    wqos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    wqos.history.kind = .KEEP_LAST_HISTORY_QOS;
    wqos.history.depth = 1;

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

    const writer = sample.ProbeSampleDataWriter.init(dw_h, alloc);
    const reader = sample.ProbeSampleDataReader.init(dr_h, alloc);

    var tx_seq: u32 = 0;
    var rx_total: u32 = 0;
    var last_rx_count: u32 = 0;
    var last_rx_id: u32 = 0;
    var next_tick_us: u64 = time.get_time_since_boot().to_us() + std.time.us_per_s;

    while (true) {
        console.poll();
        _ = rt.drive(16, 0) catch {};

        // Drain any inbound ProbeSample values from the host peer.
        while (true) {
            var incoming: sample.ProbeSample = .{};
            var info: dds.DDS.SampleInfo = .{};
            const got = reader.take_next_sample(&incoming, &info) catch false;
            if (!got) break;
            if (info.valid_data) {
                rx_total +%= 1;
                last_rx_id = incoming.id;
                last_rx_count = incoming.count;
            }
        }

        const now_us = time.get_time_since_boot().to_us();
        if (now_us >= next_tick_us) {
            next_tick_us = now_us + std.time.us_per_s;

            var pm: dds.DDS.PublicationMatchedStatus = .{};
            _ = dw_h.get_publication_matched_status(&pm);
            var sm: dds.DDS.SubscriptionMatchedStatus = .{};
            _ = dr_h.get_subscription_matched_status(&sm);

            if (pm.current_count > 0) {
                tx_seq +%= 1;
                writer.write(.{ .id = 1, .count = tx_seq }, dds.DDS.HANDLE_NIL) catch {};
            }

            const ip = lwip_ops.localIp4() orelse [4]u8{ 0, 0, 0, 0 };
            const astat = free_list.stats();
            const rstat = udp_transport.rxStats();
            const tstat = udp_transport.txStats();
            const bstat = progress.backendStats();

            console.emit(
                "GateA ip={d}.{d}.{d}.{d}:{d} m={d}/{d} tx={d} rx={d}({d}:{d}) mem={d}/{d} hw={d} drp={d}/{d} wb={d} ld={d} gap={d}us",
                .{
                    ip[0],
                    ip[1],
                    ip[2],
                    ip[3],
                    meta_port,
                    pm.current_count,
                    sm.current_count,
                    tx_seq,
                    rx_total,
                    last_rx_id,
                    last_rx_count,
                    astat.live_bytes,
                    astat.high_water_bytes,
                    rstat.rx_ring_high_water,
                    rstat.rx_ring_drops,
                    rstat.rx_chained_drops,
                    tstat.tx_would_block,
                    tstat.tx_link_down_errors,
                    bstat.max_service_gap_us,
                },
            );
        }

        if (!progress.hasPendingRx()) {
            time.sleep_ms(1);
        }
    }
}
