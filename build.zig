const std = @import("std");
const microzig = @import("microzig");
const MicroBuild = microzig.MicroBuild(.{ .rp2xxx = true });

/// Build helper for downstream MicroZig application repositories (e.g.,
/// `zzdds-pico-camera-demo`) to create a configured `zzdds_microzig` module
/// sharing the caller's `microzig`, `net`, and `zzdds` module instances.
pub fn createPicoAdapterModule(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    dds_module: *std.Build.Module,
    microzig_module: *std.Build.Module,
    net_module: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zzdds", .module = dds_module },
            .{ .name = "microzig", .module = microzig_module },
            .{ .name = "net", .module = net_module },
        },
    });
}

fn topicGenerator(b: *std.Build, dds: *std.Build.Dependency) *std.Build.Step.Run {
    const gen = b.addRunArtifact(dds.artifact("zidl"));
    gen.addArgs(&.{ "-b", "zig", "--plugin", "zzdds", "--plugin-path" });
    gen.addPrefixedFileArg("zzdds=", dds.artifact("zidl-gen-zzdds").getEmittedBin());
    return gen;
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSmall });
    const host_target = b.standardTargetOptions(.{});

    // ── Host unit tests (scripted ring/transport/backend, zero hardware) ──────
    const test_step = b.step("test", "Run host unit tests for the MCU adapter");
    const host_dds = b.dependency("zzdds", .{
        .target = host_target,
        .optimize = .Debug,
        .@"constrained-profile" = true,
        .@"wire-trace" = true,
    });
    const host_adapter_mod = b.addModule("zzdds_microzig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = host_target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zzdds", .module = host_dds.module("zzdds") },
        },
    });
    const adapter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/adapter_test.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "zzdds_microzig", .module = host_adapter_mod },
            },
        }),
    });
    adapter_tests.root_module.link_libc = true;
    test_step.dependOn(&b.addRunArtifact(adapter_tests).step);

    // ── Host Gate A unicast peer executable ───────────────────────────────────
    const host_gen = topicGenerator(b, host_dds);
    host_gen.addArgs(&.{ "--single-file", "-o" });
    const host_gen_dir = host_gen.addOutputDirectoryArg("host-probe-generated");
    host_gen.addFileArg(b.path("idl/probe_sample.idl"));
    const host_probe_mod = b.createModule(.{
        .root_source_file = host_gen_dir.path(b, "probe_sample_zzdds.zig"),
        .target = host_target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zzdds", .module = host_dds.module("zzdds") },
            .{ .name = "zidl_cdr", .module = host_dds.module("zidl_cdr") },
            .{ .name = "zidl_bindings", .module = host_dds.module("zidl_bindings") },
        },
    });
    const peer_exe = b.addExecutable(.{
        .name = "unicast_peer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("host/unicast_peer.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "zzdds", .module = host_dds.module("zzdds") },
                .{ .name = "zzdds_generated", .module = host_dds.module("zzdds_generated") },
                .{ .name = "zzdds_ext_generated", .module = host_dds.module("zzdds_ext_generated") },
                .{ .name = "probe_sample", .module = host_probe_mod },
            },
        }),
    });
    peer_exe.root_module.link_libc = true;
    const peer_step = b.step("unicast-peer", "Build and run the Linux Gate A unicast peer (pass flags after --)");
    const run_peer = b.addRunArtifact(peer_exe);
    run_peer.addPassthruArgs();
    peer_step.dependOn(&run_peer.step);
    const install_peer_step = b.step("build-unicast-peer", "Build the Linux Gate A unicast peer executable");
    install_peer_step.dependOn(&b.addInstallArtifact(peer_exe, .{}).step);

    // ── Host Gate B / Gate C fragmented peer executable ───────────────────────
    const frag_gen = topicGenerator(b, host_dds);
    frag_gen.addArgs(&.{ "--single-file", "-o" });
    const frag_gen_dir = frag_gen.addOutputDirectoryArg("host-frag-generated");
    frag_gen.addFileArg(b.path("idl/frag_sample.idl"));
    const host_frag_mod = b.createModule(.{
        .root_source_file = frag_gen_dir.path(b, "frag_sample_zzdds.zig"),
        .target = host_target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zzdds", .module = host_dds.module("zzdds") },
            .{ .name = "zidl_cdr", .module = host_dds.module("zidl_cdr") },
            .{ .name = "zidl_bindings", .module = host_dds.module("zidl_bindings") },
        },
    });
    const frag_peer_exe = b.addExecutable(.{
        .name = "frag_peer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("host/frag_peer.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "zzdds", .module = host_dds.module("zzdds") },
                .{ .name = "zzdds_generated", .module = host_dds.module("zzdds_generated") },
                .{ .name = "zzdds_ext_generated", .module = host_dds.module("zzdds_ext_generated") },
                .{ .name = "frag_sample", .module = host_frag_mod },
            },
        }),
    });
    frag_peer_exe.root_module.link_libc = true;
    const frag_peer_step = b.step("frag-peer", "Build and run the Linux Gate B/C fragmented peer (pass flags after --)");
    const run_frag_peer = b.addRunArtifact(frag_peer_exe);
    run_frag_peer.addPassthruArgs();
    frag_peer_step.dependOn(&run_frag_peer.step);
    const install_frag_peer_step = b.step("build-frag-peer", "Build the Linux Gate B/C fragmented peer executable");
    install_frag_peer_step.dependOn(&b.addInstallArtifact(frag_peer_exe, .{}).step);

    // ── Pico 2 W firmware targets ─────────────────────────────────────────────
    const participant = b.option(bool, "participant", "Build the typed in-process DDS probe") orelse false;
    const rtps_unicast = b.option(bool, "rtps-unicast", "Build the Gate A unicast RTPS Wi-Fi firmware") orelse false;
    const rtps_frag = b.option(bool, "rtps-frag", "Build the Gate B/C 48 KiB fragmented RTPS Wi-Fi firmware") orelse false;
    const multicast = b.option(bool, "multicast", "Enable SPDP multicast in Gate B/C firmware") orelse true;
    const wifi_config_path = b.option([]const u8, "wifi-config", "Absolute path to a local Zig Wi-Fi config");
    const peer_ip = b.option([]const u8, "peer-ip", "Host peer IPv4 address for unicast SPDP (e.g. 192.168.1.100)") orelse "";
    const peer_port = b.option(u16, "peer-port", "Host peer metatraffic unicast port") orelse 7410;
    const domain_id = b.option(u32, "domain-id", "DDS domain ID for Pico firmware") orelse 0;

    const mb = MicroBuild.init(b, b.dependency("microzig", .{})) orelse return;
    const board = mb.ports.rp2xxx.boards.raspberrypi.pico2_arm;
    const pico_target = b.resolveTargetQuery(board.zig_target);

    if (rtps_frag) {
        const config_path = wifi_config_path orelse @panic("-Drtps-frag=true requires -Dwifi-config=/abs/path/to/secrets.zig");
        const fw = mb.add_firmware(.{
            .name = "zzdds_pico2_rtps_frag",
            .target = board,
            .optimize = optimize,
            .root_source_file = b.path("examples/rtps_frag_probe.zig"),
        });
        const net = b.dependency("net", .{
            .target = pico_target,
            .optimize = optimize,
            .mtu = 1500,
            .pbuf_length = 1540,
            .pbuf_header_length = 22,
            .udp_pcb_count = 8,
        }).module("net");
        const dds = b.dependency("zzdds", .{
            .target = pico_target,
            .optimize = optimize,
        });
        const dds_module = dds.module("zzdds");
        const mz_mod = fw.exe.root_module.import_table.get("microzig").?;
        const adapter_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = dds_module },
                .{ .name = "microzig", .module = mz_mod },
                .{ .name = "net", .module = net },
            },
        });
        const config_mod = b.createModule(.{
            .root_source_file = .{ .cwd_relative = config_path },
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = mz_mod },
                .{ .name = "net", .module = net },
            },
        });
        const generate = topicGenerator(b, dds);
        generate.addArgs(&.{ "--no-typeobject-support", "--single-file", "-o" });
        const generated = generate.addOutputDirectoryArg("frag-generated");
        generate.addFileArg(b.path("idl/frag_sample.idl"));
        const types = b.createModule(.{
            .root_source_file = generated.path(b, "frag_sample_zzdds.zig"),
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = dds_module },
                .{ .name = "zidl_cdr", .module = dds.module("zidl_cdr") },
                .{ .name = "zidl_bindings", .module = dds.module("zidl_bindings") },
            },
        });
        const gate_opts = b.addOptions();
        gate_opts.addOption([]const u8, "peer_ip", peer_ip);
        gate_opts.addOption(u16, "peer_port", peer_port);
        gate_opts.addOption(u32, "domain_id", domain_id);
        gate_opts.addOption(bool, "multicast", multicast);

        fw.exe.root_module.addImport("zzdds_microzig", adapter_mod);
        fw.exe.root_module.addImport("zzdds", dds_module);
        fw.exe.root_module.addImport("zidl_cdr", dds.module("zidl_cdr"));
        fw.exe.root_module.addImport("net", net);
        fw.exe.root_module.addImport("wifi_config", config_mod);
        fw.exe.root_module.addImport("frag_sample", types);
        fw.exe.root_module.addOptions("gate_options", gate_opts);
        mb.install_firmware(fw, .{ .format = .elf });
        mb.install_firmware(fw, .{});
        return;
    }

    if (rtps_unicast) {
        const config_path = wifi_config_path orelse @panic("-Drtps-unicast=true requires -Dwifi-config=/abs/path/to/secrets.zig");
        const fw = mb.add_firmware(.{
            .name = "zzdds_pico2_rtps_unicast",
            .target = board,
            .optimize = optimize,
            .root_source_file = b.path("examples/rtps_unicast_probe.zig"),
        });
        const net = b.dependency("net", .{
            .target = pico_target,
            .optimize = optimize,
            .mtu = 1500,
            .pbuf_length = 1540,
            .pbuf_header_length = 22,
            .udp_pcb_count = 8,
        }).module("net");
        const dds = b.dependency("zzdds", .{
            .target = pico_target,
            .optimize = optimize,
        });
        const dds_module = dds.module("zzdds");
        const mz_mod = fw.exe.root_module.import_table.get("microzig").?;
        const adapter_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = dds_module },
                .{ .name = "microzig", .module = mz_mod },
                .{ .name = "net", .module = net },
            },
        });
        const config_mod = b.createModule(.{
            .root_source_file = .{ .cwd_relative = config_path },
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = mz_mod },
                .{ .name = "net", .module = net },
            },
        });
        const generate = topicGenerator(b, dds);
        generate.addArgs(&.{ "--no-typeobject-support", "--single-file", "-o" });
        const generated = generate.addOutputDirectoryArg("probe-generated");
        generate.addFileArg(b.path("idl/probe_sample.idl"));
        const types = b.createModule(.{
            .root_source_file = generated.path(b, "probe_sample_zzdds.zig"),
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = dds_module },
                .{ .name = "zidl_cdr", .module = dds.module("zidl_cdr") },
                .{ .name = "zidl_bindings", .module = dds.module("zidl_bindings") },
            },
        });
        const gate_opts = b.addOptions();
        gate_opts.addOption([]const u8, "peer_ip", peer_ip);
        gate_opts.addOption(u16, "peer_port", peer_port);
        gate_opts.addOption(u32, "domain_id", domain_id);

        fw.exe.root_module.addImport("zzdds_microzig", adapter_mod);
        fw.exe.root_module.addImport("zzdds", dds_module);
        fw.exe.root_module.addImport("net", net);
        fw.exe.root_module.addImport("wifi_config", config_mod);
        fw.exe.root_module.addImport("probe_sample", types);
        fw.exe.root_module.addOptions("gate_options", gate_opts);
        mb.install_firmware(fw, .{ .format = .elf });
        mb.install_firmware(fw, .{});
        return;
    }

    if (wifi_config_path) |config_path| {
        const udp = mb.add_firmware(.{
            .name = "zzdds_pico2_udp",
            .target = board,
            .optimize = optimize,
            .root_source_file = b.path("examples/udp_probe.zig"),
        });
        const net = b.dependency("net", .{
            .target = pico_target,
            .optimize = optimize,
            .mtu = 1500,
            .pbuf_length = 1540,
            .pbuf_header_length = 22,
            .udp_pcb_count = 8,
        }).module("net");
        const config = b.createModule(.{
            .root_source_file = .{ .cwd_relative = config_path },
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "microzig", .module = udp.exe.root_module.import_table.get("microzig").? },
                .{ .name = "net", .module = net },
            },
        });
        udp.exe.root_module.addImport("net", net);
        udp.exe.root_module.addImport("wifi_config", config);
        mb.install_firmware(udp, .{ .format = .elf });
        mb.install_firmware(udp, .{});
        return;
    }

    const firmware = mb.add_firmware(.{
        .name = if (participant) "zzdds_pico2_participant" else "zzdds_pico2_probe",
        .target = board,
        .optimize = optimize,
        .root_source_file = b.path("examples/probe.zig"),
    });
    const dds = b.dependency("zzdds", .{
        .target = pico_target,
        .optimize = optimize,
    });
    const dds_module = dds.module("zzdds");
    firmware.exe.root_module.addImport("zzdds", dds_module);
    const options = b.addOptions();
    options.addOption(bool, "participant", participant);
    firmware.exe.root_module.addOptions("probe_options", options);

    if (participant) {
        const generate = topicGenerator(b, dds);
        generate.addArgs(&.{ "--no-typeobject-support", "-o" });
        const generated = generate.addOutputDirectoryArg("probe-generated");
        generate.addFileArg(b.path("idl/probe_sample.idl"));
        const types = b.createModule(.{
            .root_source_file = generated.path(b, "probe_sample_zzdds.zig"),
            .target = pico_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zzdds", .module = dds_module },
                .{ .name = "zidl_cdr", .module = dds.module("zidl_cdr") },
                .{ .name = "zidl_bindings", .module = dds.module("zidl_bindings") },
            },
        });
        firmware.exe.root_module.addImport("probe_sample", types);
    }
    mb.install_firmware(firmware, .{ .format = .elf });
    mb.install_firmware(firmware, .{});
}
