//! Reclaiming first-fit coalescing free-list allocator over a caller-owned
//! static byte buffer.
//!
//! Designed for single-driver freestanding MCU targets where a bump-only
//! `FixedBufferAllocator` would monotonically exhaust SRAM under steady-state
//! DDS traffic (e.g., `QueuedReceive` datagram dupes, `HistoryCache` eviction,
//! `DATA_FRAG` reassembly). Tracks `live_bytes`, `high_water_bytes`, and
//! `alloc_failures` for telemetry and soak-test budgeting.

const std = @import("std");

pub const BoundedFreeList = struct {
    const Header = extern struct {
        size: usize, // Total block size including this header and alignment padding.
        used: usize, // 1 = allocated, 0 = free (usize keeps header 8/16-byte aligned).
    };

    const header_size = @sizeOf(Header);
    const min_align: usize = @alignOf(Header);
    const min_split_block = header_size + min_align;

    base: [*]u8,
    cap: usize,
    live_bytes: usize = 0,
    high_water_bytes: usize = 0,
    alloc_count: u64 = 0,
    free_count: u64 = 0,
    alloc_failures: u32 = 0,

    pub const Stats = struct {
        capacity_bytes: usize,
        live_bytes: usize,
        high_water_bytes: usize,
        alloc_count: u64,
        free_count: u64,
        alloc_failures: u32,
        free_blocks: usize,
        largest_free_block: usize,
    };

    pub fn init(backing: []u8) BoundedFreeList {
        const start_addr = @intFromPtr(backing.ptr);
        const aligned_start = std.mem.alignForward(usize, start_addr, min_align);
        const end_addr = start_addr + backing.len;
        const aligned_end = std.mem.alignBackward(usize, end_addr, min_align);
        const usable = if (aligned_end > aligned_start) aligned_end - aligned_start else 0;

        const self = BoundedFreeList{
            .base = @ptrFromInt(aligned_start),
            .cap = usable,
        };
        if (usable >= header_size) {
            const first: *Header = @ptrCast(@alignCast(self.base));
            first.* = .{ .size = usable, .used = 0 };
        }
        return self;
    }

    pub fn reset(self: *BoundedFreeList) void {
        self.live_bytes = 0;
        self.high_water_bytes = 0;
        self.alloc_count = 0;
        self.free_count = 0;
        self.alloc_failures = 0;
        if (self.cap >= header_size) {
            const first: *Header = @ptrCast(@alignCast(self.base));
            first.* = .{ .size = self.cap, .used = 0 };
        }
    }

    pub fn allocator(self: *BoundedFreeList) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn stats(self: *const BoundedFreeList) Stats {
        var free_blocks: usize = 0;
        var largest_free: usize = 0;
        var off: usize = 0;
        while (off + header_size <= self.cap) {
            const hdr: *const Header = @ptrCast(@alignCast(self.base + off));
            if (hdr.size < header_size or off + hdr.size > self.cap) break;
            if (hdr.used == 0) {
                free_blocks += 1;
                const payload = hdr.size - header_size;
                if (payload > largest_free) largest_free = payload;
            }
            off += hdr.size;
        }
        return .{
            .capacity_bytes = self.cap,
            .live_bytes = self.live_bytes,
            .high_water_bytes = self.high_water_bytes,
            .alloc_count = self.alloc_count,
            .free_count = self.free_count,
            .alloc_failures = self.alloc_failures,
            .free_blocks = free_blocks,
            .largest_free_block = largest_free,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = vtAlloc,
        .resize = vtResize,
        .remap = vtRemap,
        .free = vtFree,
    };

    fn headerAt(self: *BoundedFreeList, off: usize) *Header {
        return @ptrCast(@alignCast(self.base + off));
    }

    /// Locate the owning block header for `ptr` by walking blocks from base.
    /// Keeps over-aligned allocations exact without needing an extra back-pointer
    /// word inside the user payload.
    fn findBlockOffset(self: *BoundedFreeList, ptr: [*]u8) ?usize {
        const target = @intFromPtr(ptr);
        const base_addr = @intFromPtr(self.base);
        if (target < base_addr + header_size or target >= base_addr + self.cap) return null;
        var off: usize = 0;
        while (off + header_size <= self.cap) {
            const hdr = self.headerAt(off);
            if (hdr.size < header_size or off + hdr.size > self.cap) return null;
            const blk_start = base_addr + off + header_size;
            const blk_end = base_addr + off + hdr.size;
            if (target >= blk_start and target < blk_end) return off;
            off += hdr.size;
        }
        return null;
    }

    fn coalesceAll(self: *BoundedFreeList) void {
        var off: usize = 0;
        while (off + header_size <= self.cap) {
            const hdr = self.headerAt(off);
            if (hdr.size < header_size or off + hdr.size > self.cap) break;
            if (hdr.used == 0) {
                while (off + hdr.size + header_size <= self.cap) {
                    const next = self.headerAt(off + hdr.size);
                    if (next.used != 0) break;
                    hdr.size += next.size;
                }
            }
            off += hdr.size;
        }
    }

    fn vtAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *BoundedFreeList = @ptrCast(@alignCast(ctx));
        if (self.cap < header_size) {
            self.alloc_failures +%= 1;
            return null;
        }
        const req_align = @max(alignment.toByteUnits(), min_align);
        const base_addr = @intFromPtr(self.base);

        var off: usize = 0;
        while (off + header_size <= self.cap) {
            const hdr = self.headerAt(off);
            if (hdr.size < header_size or off + hdr.size > self.cap) break;
            if (hdr.used == 0) {
                const payload_start = base_addr + off + header_size;
                const aligned_ptr = std.mem.alignForward(usize, payload_start, req_align);
                const aligned_end = std.mem.alignForward(usize, aligned_ptr + len, min_align);
                const needed = aligned_end - (base_addr + off);
                if (needed <= hdr.size) {
                    const rem = hdr.size - needed;
                    if (rem >= min_split_block) {
                        const tail = self.headerAt(off + needed);
                        tail.* = .{ .size = rem, .used = 0 };
                        hdr.size = needed;
                    }
                    hdr.used = 1;
                    self.live_bytes += hdr.size;
                    if (self.live_bytes > self.high_water_bytes) {
                        self.high_water_bytes = self.live_bytes;
                    }
                    self.alloc_count +%= 1;
                    return @ptrFromInt(aligned_ptr);
                }
            }
            off += hdr.size;
        }

        self.alloc_failures +%= 1;
        return null;
    }

    fn vtResize(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *BoundedFreeList = @ptrCast(@alignCast(ctx));
        const off = self.findBlockOffset(buf.ptr) orelse return false;
        const hdr = self.headerAt(off);
        if (hdr.used == 0) return false;

        const base_addr = @intFromPtr(self.base);
        const ptr_offset_in_block = @intFromPtr(buf.ptr) - (base_addr + off);
        const needed = std.mem.alignForward(usize, ptr_offset_in_block + new_len, min_align);

        if (needed <= hdr.size) {
            const rem = hdr.size - needed;
            if (rem >= min_split_block) {
                const tail = self.headerAt(off + needed);
                tail.* = .{ .size = rem, .used = 0 };
                hdr.size = needed;
                self.live_bytes -= rem;
                self.coalesceAll();
            }
            return true;
        }

        // Try expanding into an immediately following free block.
        const next_off = off + hdr.size;
        if (next_off + header_size <= self.cap) {
            const next = self.headerAt(next_off);
            if (next.used == 0 and hdr.size + next.size >= needed) {
                const combined = hdr.size + next.size;
                const old_size = hdr.size;
                const rem = combined - needed;
                if (rem >= min_split_block) {
                    const tail = self.headerAt(off + needed);
                    tail.* = .{ .size = rem, .used = 0 };
                    hdr.size = needed;
                } else {
                    hdr.size = combined;
                }
                self.live_bytes += hdr.size - old_size;
                if (self.live_bytes > self.high_water_bytes) {
                    self.high_water_bytes = self.live_bytes;
                }
                return true;
            }
        }
        return false;
    }

    fn vtRemap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (vtResize(ctx, buf, alignment, new_len, ret_addr)) return buf.ptr;
        const fresh = vtAlloc(ctx, new_len, alignment, ret_addr) orelse return null;
        const copy_len = @min(buf.len, new_len);
        @memcpy(fresh[0..copy_len], buf[0..copy_len]);
        vtFree(ctx, buf, alignment, ret_addr);
        return fresh;
    }

    fn vtFree(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *BoundedFreeList = @ptrCast(@alignCast(ctx));
        const off = self.findBlockOffset(buf.ptr) orelse return;
        const hdr = self.headerAt(off);
        if (hdr.used == 0) return;
        hdr.used = 0;
        self.live_bytes -= hdr.size;
        self.free_count +%= 1;
        self.coalesceAll();
    }
};
