//! Allocator adapter that puts large allocations on 2 MiB transparent huge pages.
//!
//! A long-lived `Evm` keeps hundreds of megabytes in a few large blocks: the
//! `DispatchCache` schedule slabs (`slab_pool.zig`) and the `Database` hash
//! tables. On 4 KiB pages every one of those pages needs its own TLB entry, and
//! they compete for the second-level TLB with the 4 KiB pages of JIT code.
//! On 2 MiB pages one entry covers 512 times as much.
//!
//! Linux hosts commonly run with `transparent_hugepage/enabled = madvise`: the
//! kernel backs a range with huge pages only after `madvise(MADV_HUGEPAGE)`,
//! and only where a whole 2 MiB-aligned extent lies inside the mapping. This
//! adapter therefore asks its backing allocator for 2 MiB alignment on every
//! request of at least `huge_page_size` bytes and advises the whole huge pages
//! inside the block before the caller first touches it. Smaller requests pass
//! through unchanged, so small and short-lived allocations cost nothing extra.
//!
//! The advice is a hint. A kernel without huge-page support refuses it and the
//! block stays valid on base pages; `refused` counts those blocks so a host
//! can tell that the hint is not taking effect. On targets other than 64-bit
//! Linux the adapter forwards every call unchanged.
//!
//! Ownership: the adapter owns nothing. Every block belongs to the backing
//! allocator and is returned to it with the alignment it was requested with,
//! which depends only on the block's length. `resize` and `remap` refuse a
//! change that would move a block across `huge_page_size`, because the two
//! sides use different alignments; the caller then allocates, copies and frees.
const std = @import("std");
const builtin = @import("builtin");
const invariant = @import("invariant.zig");

pub const HugePageAllocator = struct {
    const Self = @This();

    /// Size of a transparent huge page on x86_64 and on aarch64 with 4 KiB pages.
    pub const huge_page_size: usize = 2 * 1024 * 1024;

    /// True where the adapter aligns and advises. Elsewhere it only forwards.
    pub const enabled = builtin.os.tag == .linux and @sizeOf(usize) >= 8 and
        std.heap.page_size_max <= huge_page_size;

    backing: std.mem.Allocator,
    /// Bytes of live or freed blocks the kernel accepted the hint for, in total.
    advised: usize = 0,
    /// Blocks the kernel refused the hint for. They stay on base pages.
    refused: usize = 0,

    pub fn init(backing: std.mem.Allocator) Self {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// True when a block of `len` bytes is aligned to and advised for huge pages.
    pub inline fn isHuge(len: usize) bool {
        return enabled and len >= huge_page_size;
    }

    /// The alignment a block of `len` bytes is requested and freed with.
    inline fn alignmentFor(len: usize, alignment: std.mem.Alignment) std.mem.Alignment {
        if (!isHuge(len)) return alignment;
        return alignment.max(.fromByteUnits(huge_page_size));
    }

    /// Hint the whole huge pages inside `[ptr, ptr + len)`. `ptr` is 2 MiB
    /// aligned. Bytes past the last whole huge page are left alone, so the hint
    /// never reaches memory outside the block.
    fn advise(self: *Self, ptr: [*]u8, len: usize) void {
        if (comptime !enabled) return;
        invariant.assert(@intFromPtr(ptr) % huge_page_size == 0, "HugePageAllocator.advise: ptr not huge-page aligned");
        const whole = len & ~(huge_page_size - 1);
        invariant.assert(whole <= len, "HugePageAllocator.advise: advised bytes exceed allocation");
        if (whole == 0) return;
        const rc = std.os.linux.madvise(ptr, whole, std.os.linux.MADV.HUGEPAGE);
        if (std.os.linux.errno(rc) == .SUCCESS) {
            self.advised +|= whole;
        } else {
            self.refused +|= 1;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignmentFor(len, alignment), ra) orelse return null;
        invariant.assert(!isHuge(len) or @intFromPtr(ptr) % huge_page_size == 0, "HugePageAllocator.alloc: misaligned");
        if (isHuge(len)) self.advise(ptr, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (isHuge(memory.len) != isHuge(new_len)) return false;
        if (!self.backing.rawResize(memory, alignmentFor(memory.len, alignment), new_len, ra)) return false;
        if (isHuge(new_len) and new_len > memory.len) self.advise(memory.ptr, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (isHuge(memory.len) != isHuge(new_len)) return null;
        const ptr = self.backing.rawRemap(memory, alignmentFor(memory.len, alignment), new_len, ra) orelse return null;
        invariant.assert(!isHuge(new_len) or @intFromPtr(ptr) % huge_page_size == 0, "HugePageAllocator: misaligned");
        if (isHuge(new_len) and (ptr != memory.ptr or new_len > memory.len)) self.advise(ptr, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignmentFor(memory.len, alignment), ra);
    }
};

const testing = std.testing;
const huge = HugePageAllocator.huge_page_size;

test "HugePageAllocator passes small blocks through and aligns large ones to a huge page" {
    var adapter = HugePageAllocator.init(testing.allocator);
    const a = adapter.allocator();

    const small = try a.alloc(u8, 4096);
    defer a.free(small);
    @memset(small, 0x11);
    try testing.expectEqual(@as(usize, 0), adapter.advised + adapter.refused);

    const large = try a.alloc(u64, (2 * huge + 4096) / 8);
    defer a.free(large);
    @memset(large, 0x2222_2222_2222_2222);
    try testing.expectEqual(@as(u64, 0x2222_2222_2222_2222), large[large.len - 1]);
    if (!HugePageAllocator.enabled) return;
    try testing.expectEqual(@as(usize, 0), @intFromPtr(large.ptr) % huge);
    // Either the kernel took the hint for the two whole huge pages, or it
    // refused the block. The tail past the last whole huge page is never hinted.
    try testing.expect((adapter.advised == 2 * huge and adapter.refused == 0) or
        (adapter.advised == 0 and adapter.refused == 1));
}

test "HugePageAllocator frees with the alignment it allocated with across growth and shrink" {
    var adapter = HugePageAllocator.init(testing.allocator);
    const a = adapter.allocator();

    // Growing across the huge-page size moves the block: the two sides use
    // different alignments, so resize in place is refused in both directions.
    var block = try a.alloc(u8, huge - 4096);
    block[0] = 0xA5;
    block[block.len - 1] = 0x5A;
    if (HugePageAllocator.enabled) try testing.expect(!a.resize(block, huge));
    block = try a.realloc(block, 3 * huge);
    try testing.expectEqual(@as(u8, 0xA5), block[0]);
    try testing.expectEqual(@as(u8, 0x5A), block[huge - 4096 - 1]);
    if (HugePageAllocator.enabled) {
        try testing.expectEqual(@as(usize, 0), @intFromPtr(block.ptr) % huge);
        try testing.expect(!a.resize(block, 4096));
    }

    // Shrinking within the huge class keeps the block's contents and alignment.
    block[2 * huge] = 0x77;
    block = try a.realloc(block, 2 * huge + 1);
    try testing.expectEqual(@as(u8, 0x77), block[2 * huge]);

    block = try a.realloc(block, 64);
    try testing.expectEqual(@as(u8, 0xA5), block[0]);
    a.free(block);
}

test "HugePageAllocator reports a refused backing allocation as OutOfMemory and leaks nothing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var adapter = HugePageAllocator.init(failing.allocator());
    const a = adapter.allocator();

    const kept = try a.alloc(u8, 3 * huge);
    defer a.free(kept);
    kept[3 * huge - 1] = 1;

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 2 * huge));
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 64));
    try testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize)));
    try testing.expectEqual(@as(u8, 1), kept[3 * huge - 1]);
}
