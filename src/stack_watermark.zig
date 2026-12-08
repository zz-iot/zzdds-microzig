//! Stack painting and high-water measurement for Cortex-M33 / MicroZig targets.
//!
//! Paints unused SRAM between `microzig_heap_start` and the current stack
//! pointer (minus a safety guard margin) with a 32-bit sentinel (`0xA5A55A5A`),
//! then scans upward from `microzig_heap_start` to find the lowest touched word
//! and report peak stack usage in bytes.

const std = @import("std");
const builtin = @import("builtin");

pub const SENTINEL: u32 = 0xA5A5_5A5A;

pub const Watermark = struct {
    peak_used_bytes: usize = 0,
    free_margin_bytes: usize = 0,
    total_region_bytes: usize = 0,
};

/// Portable slice-based stack painter (used by host tests and freestanding wrapper).
pub fn paintWords(words: []volatile u32) void {
    for (words) |*w| {
        w.* = SENTINEL;
    }
}

/// Measure peak stack usage assuming stack grows downward from the end of `words`
/// toward index 0.
pub fn measureWords(words: []const volatile u32) Watermark {
    var untouched: usize = 0;
    while (untouched < words.len and words[untouched] == SENTINEL) : (untouched += 1) {}
    const total = words.len * @sizeOf(u32);
    const free_margin = untouched * @sizeOf(u32);
    return .{
        .peak_used_bytes = total - free_margin,
        .free_margin_bytes = free_margin,
        .total_region_bytes = total,
    };
}

const is_arm_freestanding = builtin.os.tag == .freestanding and builtin.cpu.arch.isArm();

extern var microzig_heap_start: u8;
extern var microzig_heap_end: u8;

/// Paint unused SRAM between `microzig_heap_start` and `SP - guard_bytes`.
/// Call early in `main()` before starting the superloop or network stack.
pub noinline fn paint(guard_bytes: usize) void {
    if (comptime !is_arm_freestanding) return;
    const sp = readSp();
    const start = std.mem.alignForward(usize, @intFromPtr(&microzig_heap_start), @alignOf(u32));
    const safe_guard = @max(guard_bytes, 256);
    if (sp <= start + safe_guard) return;
    const end = std.mem.alignBackward(usize, sp - safe_guard, @alignOf(u32));
    if (end <= start) return;
    const count = (end - start) / @sizeOf(u32);
    const ptr: [*]volatile u32 = @ptrFromInt(start);
    paintWords(ptr[0..count]);
}

/// Measure peak stack usage from `microzig_heap_end` down to the lowest
/// non-sentinel word above `microzig_heap_start`.
pub noinline fn measure() Watermark {
    if (comptime !is_arm_freestanding) return .{};
    const start = std.mem.alignForward(usize, @intFromPtr(&microzig_heap_start), @alignOf(u32));
    const end = std.mem.alignBackward(usize, @intFromPtr(&microzig_heap_end), @alignOf(u32));
    if (end <= start) return .{};
    const count = (end - start) / @sizeOf(u32);
    const ptr: [*]const volatile u32 = @ptrFromInt(start);
    return measureWords(ptr[0..count]);
}

inline fn readSp() usize {
    return asm volatile ("mov %[sp], sp"
        : [sp] "=r" (-> usize),
    );
}
