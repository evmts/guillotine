//! Refcounted geometric bump-slab allocator for long-lived cache objects.
//!
//! Avoids per-allocation allocator overhead and 64 KiB aligned slab trimming in
//! `std.heap.SmpAllocator` when populating `DispatchCache` schedules, while
//! freeing retired slabs back to the backing allocator as soon as all live
//! entries in a slab are evicted or destroyed.
//!
//! Slabs grow geometrically from 32 KiB to 2 MiB. A full-size slab is exactly
//! one transparent huge page, so a backing `HugePageAllocator`
//! (`huge_page_allocator.zig`) places the schedules of a large cache on 2 MiB
//! pages; small caches never reach that size and stay on base pages.
const std = @import("std");
const invariant = @import("invariant.zig");

pub const SlabPool = struct {
    const Self = @This();

    const initial_slab_size: usize = 32 * 1024;
    const max_slab_size: usize = 2 * 1024 * 1024;
    const header_align = @alignOf(usize);
    const tag_size = @sizeOf(*Slab);
    const slab_header_len = std.mem.alignForward(usize, @sizeOf(Slab), @alignOf(*Slab));

    const Slab = struct {
        prev: ?*Slab = null,
        next: ?*Slab = null,
        mem: []align(header_align) u8,
        offset: usize,
        live: usize,
    };

    backing: std.mem.Allocator,
    slabs: ?*Slab = null,
    current: ?*Slab = null,
    next_slab_size: usize = initial_slab_size,

    pub fn init(backing: std.mem.Allocator) Self {
        return .{ .backing = backing };
    }

    pub fn deinit(self: *Self) void {
        var cur = self.slabs;
        while (cur) |slab| {
            invariant.assert(slab.offset <= slab.mem.len, "SlabPool.deinit: slab offset exceeds capacity");
            const next = slab.next;
            self.backing.free(slab.mem);
            cur = next;
        }
        self.slabs = null;
        self.current = null;
        self.next_slab_size = initial_slab_size;
    }

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    inline fn slabOf(ptr: [*]u8) *Slab {
        const tag_ptr: *const *Slab = @ptrFromInt(@intFromPtr(ptr) - tag_size);
        const slab = tag_ptr.*;
        invariant.assert(slab.live > 0, "SlabPool.slabOf: tag points to slab with zero live allocations");
        invariant.assert(slab.offset >= slab_header_len, "SlabPool.slabOf: offset below slab header");
        invariant.assert(slab.offset <= slab.mem.len, "SlabPool.slabOf: offset exceeds slab capacity");
        return slab;
    }

    inline fn alignForwardChecked(addr: usize, alignment: usize) ?usize {
        const mask = alignment - 1;
        const sum, const ov = @addWithOverflow(addr, mask);
        if (ov != 0) return null;
        return sum & ~mask;
    }

    inline fn tryBump(slab: *Slab, len: usize, eff_align: usize) ?[*]u8 {
        const base = @intFromPtr(slab.mem.ptr);
        const cur, const ov0 = @addWithOverflow(base, slab.offset);
        if (ov0 != 0) return null;
        const min_start, const ov1 = @addWithOverflow(cur, tag_size);
        if (ov1 != 0) return null;
        const start = alignForwardChecked(min_start, eff_align) orelse return null;
        const end, const ov2 = @addWithOverflow(start, len);
        if (ov2 != 0 or end > base + slab.mem.len) return null;
        const tag_ptr: **Slab = @ptrFromInt(start - tag_size);
        tag_ptr.* = slab;
        slab.offset = end - base;
        slab.live += 1;
        return @ptrFromInt(start);
    }

    fn allocSlow(self: *Self, len: usize, eff_align: usize) ?[*]u8 {
        @branchHint(.cold);
        const overhead, const ov0 = @addWithOverflow(slab_header_len + tag_size, eff_align);
        if (ov0 != 0) return null;
        const min_bytes, const ov1 = @addWithOverflow(overhead, len);
        if (ov1 != 0) return null;
        const aligned_min = alignForwardChecked(min_bytes, 4096) orelse return null;
        const dedicated = min_bytes > self.next_slab_size and min_bytes > max_slab_size / 2;
        const slab_bytes = if (dedicated) aligned_min else @max(self.next_slab_size, aligned_min);
        const mem = self.backing.alignedAlloc(u8, .fromByteUnits(header_align), slab_bytes) catch return null;
        const slab: *Slab = @ptrCast(@alignCast(mem.ptr));
        slab.* = .{
            .prev = null,
            .next = self.slabs,
            .mem = mem,
            .offset = slab_header_len,
            .live = 0,
        };
        const ptr = tryBump(slab, len, eff_align) orelse {
            self.backing.free(mem);
            return null;
        };
        invariant.assert(slab.live == 1, "SlabPool.allocSlow: fresh slab live count must be 1");
        invariant.assert(slab.offset <= slab.mem.len, "SlabPool.allocSlow: slab offset exceeds capacity");
        invariant.assert(@intFromPtr(ptr) % eff_align == 0, "SlabPool.allocSlow: returned pointer misaligned");
        if (self.slabs) |head| head.prev = slab;
        self.slabs = slab;
        if (!dedicated) {
            // An empty slab is freed when its last allocation is, unless it is
            // `current`. Once it stops being `current` nothing would free it
            // before `deinit`, so release it here.
            if (self.current) |old| {
                if (old.live == 0) {
                    if (old.prev) |prev| prev.next = old.next else self.slabs = old.next;
                    if (old.next) |next| next.prev = old.prev;
                    self.backing.free(old.mem);
                }
            }
            self.current = slab;
            self.next_slab_size = @min(self.next_slab_size * 2, max_slab_size);
            invariant.assert(self.next_slab_size <= max_slab_size, "SlabPool.allocSlow: next_slab_size exceeds max");
        }
        return ptr;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        _ = ra;
        const self: *Self = @ptrCast(@alignCast(ctx));
        const eff_align = @max(alignment.toByteUnits(), @alignOf(*Slab));
        if (len == 0) return @ptrFromInt(eff_align);
        if (self.current) |cur| {
            if (tryBump(cur, len, eff_align)) |ptr| return ptr;
        }
        return self.allocSlow(len, eff_align);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        _ = ctx;
        _ = alignment;
        _ = ra;
        if (memory.len == 0) return new_len == 0;
        if (new_len == 0) return false;
        const slab = slabOf(memory.ptr);
        const base = @intFromPtr(slab.mem.ptr);
        const start = @intFromPtr(memory.ptr);
        if (start + memory.len == base + slab.offset) {
            const new_end, const ov = @addWithOverflow(start, new_len);
            if (ov == 0 and new_end <= base + slab.mem.len) {
                slab.offset = new_end - base;
                return true;
            }
        }
        return new_len <= memory.len;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        if (resize(ctx, memory, alignment, new_len, ra)) return memory.ptr;
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        _ = alignment;
        _ = ra;
        if (memory.len == 0) return;
        const self: *Self = @ptrCast(@alignCast(ctx));
        const slab = slabOf(memory.ptr);
        slab.live -= 1;
        if (slab.live != 0) return;
        if (slab == self.current) {
            slab.offset = slab_header_len;
            return;
        }
        if (slab.prev) |prev| prev.next = slab.next else self.slabs = slab.next;
        if (slab.next) |next| next.prev = slab.prev;
        self.backing.free(slab.mem);
    }
};

test "SlabPool allocates, aligns, resizes, reclaims retired slabs, and deinitializes cleanly" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // Small aligned allocations across multiple slabs.
    var blocks = std.ArrayList([]align(32) u8).empty;
    defer blocks.deinit(std.testing.allocator);
    for (0..40) |i| {
        const slice = try a.alignedAlloc(u8, .fromByteUnits(32), 4096);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(slice.ptr) % 32);
        @memset(slice, @truncate(i));
        try blocks.append(std.testing.allocator, slice);
    }
    try std.testing.expect(pool.slabs != null);
    try std.testing.expect(pool.slabs.?.next != null);

    // Dedicated oversized allocation reclaims immediately on free.
    const big = try a.alloc(u8, 1200 * 1024);
    @memset(big, 0xAB);
    a.free(big);

    // Freeing all earlier allocations frees retired slabs and resets current.
    for (blocks.items, 0..) |slice, i| {
        try std.testing.expectEqual(@as(u8, @truncate(i)), slice[0]);
        a.free(slice);
    }
    try std.testing.expect(pool.current != null);
    try std.testing.expectEqual(@as(usize, 0), pool.current.?.live);
    try std.testing.expect(pool.slabs == pool.current);
    try std.testing.expect(pool.current.?.next == null);
}

test "SlabPool handles zero-length alloc/resize/realloc and overflow cleanly" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    const empty = try a.alloc(u8, 0);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expect(pool.slabs == null);
    a.free(empty);

    const buf = try a.alloc(u8, 64);
    try std.testing.expect(!SlabPool.resize(&pool, buf, .fromByteUnits(1), 0, 0));
    try std.testing.expectEqual(@as(usize, 1), pool.current.?.live);
    const shrunk = try a.realloc(buf, 0);
    try std.testing.expectEqual(@as(usize, 0), shrunk.len);
    try std.testing.expectEqual(@as(usize, 0), pool.current.?.live);
    a.free(shrunk);

    // Extreme lengths near maxInt(usize) must return OutOfMemory, never overflow/panic.
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize)));
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize) - 64));
}

test "SlabPool in-place tail resize, non-tail shrink/reject, remap, 64B align, and OOM" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // 64-byte alignment check.
    const aligned64 = try a.alignedAlloc(u8, .fromByteUnits(64), 128);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(aligned64.ptr) % 64);

    // Tail allocation can grow and shrink in place via resize & remap.
    const tail = try a.alloc(u8, 64);
    @memset(tail, 0x55);
    try std.testing.expect(a.resize(tail, 192));
    const grown = tail.ptr[0..192];
    try std.testing.expect(a.resize(grown, 96));
    const remapped = a.remap(grown[0..96], 160) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(tail.ptr), @intFromPtr(remapped.ptr));
    try std.testing.expectEqual(@as(u8, 0x55), remapped[0]);

    // Non-tail allocation can shrink in place but must refuse in-place grow.
    try std.testing.expect(a.resize(aligned64, 64));
    try std.testing.expect(!a.resize(aligned64[0..64], 256));
    try std.testing.expect(a.remap(aligned64[0..64], 256) == null);

    a.free(remapped);
    a.free(aligned64[0..64]);

    // Backing allocator OOM returns OutOfMemory cleanly with zero leaks.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var oom_pool = SlabPool.init(failing.allocator());
    defer oom_pool.deinit();
    try std.testing.expectError(error.OutOfMemory, oom_pool.allocator().alloc(u8, 128));
}

test "SlabPool frees an empty current slab when a larger request replaces it" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // The first slab is 32 KiB. Empty it, then ask for more than it holds.
    const first = try a.alloc(u8, 1024);
    const first_slab = pool.current.?;
    a.free(first);
    try std.testing.expectEqual(@as(usize, 0), first_slab.live);

    const second = try a.alloc(u8, 48 * 1024);
    defer a.free(second);
    @memset(second, 0xCD);
    // Only the slab that serves `second` is left: the empty one was released
    // instead of staying linked until `deinit`.
    try std.testing.expect(pool.current.? == pool.slabs.?);
    try std.testing.expect(pool.slabs.?.next == null);
    try std.testing.expectEqual(@as(usize, 1), pool.current.?.live);

    // A current slab that still holds a live allocation is kept when replaced.
    const third = try a.alloc(u8, 100 * 1024);
    defer a.free(third);
    try std.testing.expect(pool.slabs.?.next != null);
    try std.testing.expectEqual(@as(u8, 0xCD), second[second.len - 1]);
}

test "SlabPool full-size slabs are one huge page behind a HugePageAllocator" {
    const HugePageAllocator = @import("huge_page_allocator.zig").HugePageAllocator;
    var huge = HugePageAllocator.init(std.testing.allocator);
    var pool = SlabPool.init(huge.allocator());
    defer pool.deinit();
    const a = pool.allocator();

    var blocks = std.ArrayList([]u8).empty;
    defer blocks.deinit(std.testing.allocator);
    defer for (blocks.items) |block| a.free(block);
    // 6 MiB of 64 KiB blocks walks the geometric growth up to full-size slabs.
    for (0..96) |i| {
        const block = try a.alloc(u8, 64 * 1024);
        @memset(block, @truncate(i));
        try blocks.append(std.testing.allocator, block);
    }
    const newest = pool.current.?;
    try std.testing.expectEqual(SlabPool.max_slab_size, newest.mem.len);
    try std.testing.expectEqual(HugePageAllocator.huge_page_size, SlabPool.max_slab_size);
    if (!HugePageAllocator.enabled) return;
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(newest.mem.ptr) % HugePageAllocator.huge_page_size);
    try std.testing.expect(huge.advised >= SlabPool.max_slab_size or huge.refused > 0);
}
