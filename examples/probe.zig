const std = @import("std");
const microzig = @import("microzig");
const dds = @import("zzdds");
const Clock = dds.util.time.Clock;
const runtime = dds.runtime;
pub const std_options: std.Options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}

// This probe only calls drive with a zero wait budget.
const Pump = struct {
    sequence: u32 = 0,

    const progress: runtime.ProgressBackend.Vtable = .{
        .wake = wake,
        .wake_all = wake,
        .prepare_wait = prepareWait,
        .wait = wait,
        .service = service,
    };
    const clock: Clock.Vtable = .{ .now_ns = nowNs, .sleep_ns = sleepNs };

    fn wake(ctx: *anyopaque) void {
        const self: *Pump = @ptrCast(@alignCast(ctx));
        self.sequence +%= 1;
    }
    fn prepareWait(ctx: *anyopaque) u32 {
        const self: *Pump = @ptrCast(@alignCast(ctx));
        return self.sequence;
    }
    fn wait(_: *anyopaque, _: ?i64, _: u32) void {
        @panic("probe attempted a blocking wait");
    }
    fn service(_: *anyopaque, _: u32) runtime.ServiceResult {
        return .{};
    }
    fn nowNs(_: *anyopaque) i64 {
        return @as(i64, @intCast(microzig.hal.time.get_time_since_boot().to_us())) * 1000;
    }
    fn sleepNs(_: *anyopaque, _: i64) void {
        @panic("probe attempted to sleep");
    }
};

const ProbeRequest = struct {
    request: runtime.Request = .init(run),
    completed: bool = false,

    fn run(req: *runtime.Request, _: *runtime.Turn) runtime.Outcome {
        const self: *ProbeRequest = @fieldParentPtr("request", req);
        self.completed = true;
        return .done;
    }
};

const participant = @import("probe_options").participant;

pub fn main() !void {
    if (participant) {
        const usb_report = @import("usb_report.zig");
        const app = @import("participant.zig");
        usb_report.init();
        runProbe() catch |err| usb_report.report(err, app.zzdds_probe_arena_high_water);
        usb_report.report(null, app.zzdds_probe_arena_high_water);
    }
    try runProbe();
}

fn runProbe() !void {
    var pump: Pump = .{};
    var rt = runtime.Runtime.init(
        .{ .ctx = &pump, .vtable = &Pump.clock },
        .{ .ctx = &pump, .vtable = &Pump.progress },
        .{ .mode = .manual },
    );
    defer rt.deinit();
    defer rt.releaseOwner();

    var context = runtime.Context.init(&rt, 1);
    defer context.deinit();
    defer context.close();

    var probe: ProbeRequest = .{};
    try rt.submitInternal(&context, &probe.request);
    const result = try rt.drive(1, 0);
    if (result.turns != 1 or !probe.completed) @panic("manual runtime did not complete the request");
    if (participant) try @import("participant.zig").run(&rt);
}
