const std = @import("std");
const builtin = @import("builtin");
const dds = @import("zzdds");
const sample = @import("probe_sample");

// The arena is experimental firmware storage. Its capacity is independent
// of DDS history and queue limits.
var storage: [192 * 1024]u8 = undefined;
var arena = std.heap.FixedBufferAllocator.init(&storage);

export var zzdds_probe_passed: u32 = 0;
pub export var zzdds_probe_arena_high_water: usize = 0;

fn measuredAllocator() std.mem.Allocator {
    return .{ .ptr = &arena, .vtable = &.{
        .alloc = measureAlloc,
        .resize = measureResize,
        .remap = measureRemap,
        .free = std.heap.FixedBufferAllocator.free,
    } };
}

fn updateHighWater(ctx: *anyopaque) void {
    const buffer: *const std.heap.FixedBufferAllocator = @ptrCast(@alignCast(ctx));
    const high_water: *volatile usize = &zzdds_probe_arena_high_water;
    high_water.* = @max(high_water.*, buffer.end_index);
}

fn measureAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
    const memory = std.heap.FixedBufferAllocator.alloc(ctx, len, alignment, address);
    updateHighWater(ctx);
    return memory;
}

fn measureResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) bool {
    const resized = std.heap.FixedBufferAllocator.resize(ctx, memory, alignment, len, address);
    updateHighWater(ctx);
    return resized;
}

fn measureRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) ?[*]u8 {
    const remapped = std.heap.FixedBufferAllocator.remap(ctx, memory, alignment, len, address);
    updateHighWater(ctx);
    return remapped;
}

const Node = struct {
    transport: *dds.intraprocess.MemoryTransport,
    discovery: *dds.intraprocess.DirectDiscovery,
    factory: *dds.dcps.DomainParticipantFactoryImpl,
    participant: dds.DDS.DomainParticipant,

    fn init(delivery: *dds.intraprocess.IntraProcessDelivery, alloc: std.mem.Allocator, rt: *dds.runtime.Runtime) !Node {
        const transport = try delivery.newTransport();
        errdefer transport.deinit();
        const discovery = try delivery.newDiscovery();
        errdefer discovery.deinit();
        const factory = try dds.dcps.DomainParticipantFactoryImpl.init(
            alloc,
            transport.transport(),
            discovery.toDiscovery(),
            .{},
            .host_based,
            .{},
        );
        errdefer factory.deinit();
        try factory.selectRuntime(rt);
        const impl = factory.createParticipantWithConfigOwned(0, &.{}, null, 0, .{}, null) orelse
            return error.ParticipantCreationFailed;
        return .{
            .transport = transport,
            .discovery = discovery,
            .factory = factory,
            .participant = impl.toDDSParticipant(),
        };
    }

    fn deinit(self: Node) void {
        self.factory.deinit();
        self.discovery.deinit();
        self.transport.deinit();
    }
};

pub fn run(rt: *dds.runtime.Runtime) !void {
    try roundTrip(rt);
    @as(*volatile u32, &zzdds_probe_passed).* = 1;
}

fn roundTrip(rt: *dds.runtime.Runtime) !void {
    const alloc = measuredAllocator();
    if (builtin.os.tag == .freestanding) {
        dds.util.time.configureFreestandingClocks(rt.clock, null);
        dds.util.listener_identity.configureFreestandingAllocator(alloc);
    }

    var delivery = try dds.intraprocess.IntraProcessDelivery.init(alloc);
    defer delivery.deinit();
    const sending = try Node.init(&delivery, alloc, rt);
    defer sending.deinit();
    const receiving = try Node.init(&delivery, alloc, rt);
    defer receiving.deinit();

    const send_topic = sending.participant.create_topic("PicoProbe", "ProbeSample", .{}, null, 0);
    const recv_topic = receiving.participant.create_topic("PicoProbe", "ProbeSample", .{}, null, 0);
    if (send_topic.ptr == dds.dcps.nil_topic.ptr or recv_topic.ptr == dds.dcps.nil_topic.ptr)
        return error.TopicCreationFailed;
    const pub_handle = sending.participant.create_publisher(.{}, null, 0);
    const sub_handle = receiving.participant.create_subscriber(.{}, null, 0);
    if (pub_handle.ptr == dds.dcps.nil_publisher.ptr or sub_handle.ptr == dds.dcps.nil_subscriber.ptr)
        return error.PublisherOrSubscriberCreationFailed;
    const description = @as(*dds.dcps.TopicImpl, @ptrCast(@alignCast(recv_topic.ptr))).toTopicDescription();
    const reader_handle = sub_handle.create_datareader(description, .{}, null, 0);
    const writer_handle = pub_handle.create_datawriter(send_topic, .{}, null, 0);
    if (reader_handle.ptr == dds.dcps.nil_datareader.ptr or writer_handle.ptr == dds.dcps.nil_datawriter.ptr)
        return error.EndpointCreationFailed;
    const reader = sample.ProbeSampleDataReader.init(reader_handle, alloc);
    const writer = sample.ProbeSampleDataWriter.init(writer_handle, alloc);

    try writer.write(.{ .id = 7, .count = 42 }, 0);
    for (0..16) |_| {
        _ = try rt.drive(32, 0);
        var value: sample.ProbeSample = .{};
        var info: dds.DDS.SampleInfo = .{};
        if (try reader.take_next_sample(&value, &info)) {
            if (!info.valid_data or value.id != 7 or value.count != 42) return error.WrongSample;
            return;
        }
    }
    return error.NoSample;
}
