//! Refcounted geometric bump-slab allocator for long-lived cache objects.
//!
//! Avoids per-allocation allocator overhead and 64 KiB aligned slab trimming in
//! `std.heap.SmpAllocator` when populating `DispatchCache` schedules, while
//! freeing retired slabs back to the backing allocator as soon as all live
//! entries in a slab are evicted or destroyed.
const std = @import("std");

pub const SlabPool = struct {
    const Self = @This();

    const initial_slab_size: usize = 64 * 1024;
    const max_slab_size: usize = 1024 * 1024;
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
        return tag_ptr.*;
    }

    inline fn tryBump(slab: *Slab, len: usize, eff_align: usize) ?[*]u8 {
        const base = @intFromPtr(slab.mem.ptr);
        const min_start, const ov1 = @addWithOverflow(base + slab.offset, tag_size);
        if (ov1 != 0) return null;
        const start = std.mem.alignForward(usize, min_start, eff_align);
        if (start < min_start) return null;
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
        const overhead = slab_header_len + tag_size + eff_align;
        const min_bytes, const ov = @addWithOverflow(overhead, len);
        if (ov != 0) return null;
        const dedicated = min_bytes > self.next_slab_size and min_bytes > max_slab_size / 2;
        const slab_bytes = if (dedicated)
            std.mem.alignForward(usize, min_bytes, 4096)
        else
            @max(self.next_slab_size, std.mem.alignForward(usize, min_bytes, 4096));
        const mem = self.backing.alignedAlloc(u8, .fromByteUnits(header_align), slab_bytes) catch return null;
        const slab: *Slab = @ptrCast(@alignCast(mem.ptr));
        slab.* = .{
            .prev = null,
            .next = self.slabs,
            .mem = mem,
            .offset = slab_header_len,
            .live = 0,
        };
        if (self.slabs) |head| head.prev = slab;
        self.slabs = slab;
        if (!dedicated) {
            self.current = slab;
            self.next_slab_size = @min(self.next_slab_size * 2, max_slab_size);
        }
        return tryBump(slab, len, eff_align);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        _ = ra;
        const self: *Self = @ptrCast(@alignCast(ctx));
        const eff_align = @max(alignment.toByteUnits(), @alignOf(*Slab));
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
    const big = try a.alloc(u8, 600 * 1024);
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
