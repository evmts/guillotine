//! Refcounted geometric bump-slab allocator for long-lived cache objects.
//!
//! Avoids per-allocation allocator overhead and 64 KiB aligned slab trimming in
//! `std.heap.SmpAllocator` when populating `DispatchCache` schedules and
//! `Database` contract code, while freeing retired slabs back to the backing
//! allocator as soon as all live entries in a slab are evicted or destroyed.
//!
//! Slabs grow geometrically from 32 KiB to 2 MiB. A full-size slab is exactly
//! one transparent huge page, so a backing `HugePageAllocator`
//! (`huge_page_allocator.zig`) places the allocations of a large pool on 2 MiB
//! pages; small pools never reach that size and stay on base pages.
//!
//! Freed allocations at a slab tail rewind the bump pointer immediately. Freed
//! interior allocations between 48 B and 64 KiB are linked into exact
//! `2^k`/`3*2^(k-1)` size-class free bins (and into a per-slab list so an empty
//! slab unlinks all its pooled blocks before being reset or returned to the
//! backing allocator).
const std = @import("std");
const invariant = @import("invariant.zig");

pub const SlabPool = struct {
    const Self = @This();

    const initial_slab_size: usize = 32 * 1024;
    const max_slab_size: usize = 2 * 1024 * 1024;
    const header_align = @alignOf(usize);
    const tag_size = @sizeOf(*Slab);
    const slab_header_len = std.mem.alignForward(usize, @sizeOf(Slab), @alignOf(*Slab));
    const min_pooled_len: usize = 48;
    const max_pooled_len: usize = 64 * 1024;
    const num_bins: usize = 22;
    const bin_scan_limit: usize = 4;

    const FreeNode = struct {
        prev_bin: ?*FreeNode,
        next_bin: ?*FreeNode,
        prev_slab: ?*FreeNode,
        next_slab: ?*FreeNode,
        bin: u8,
    };

    comptime {
        if (@sizeOf(FreeNode) > min_pooled_len) @compileError("FreeNode exceeds min_pooled_len");
    }

    const Slab = struct {
        prev: ?*Slab = null,
        next: ?*Slab = null,
        pooled: ?*FreeNode = null,
        mem: []align(header_align) u8,
        offset: usize,
        live: usize,
    };

    backing: std.mem.Allocator,
    slabs: ?*Slab = null,
    current: ?*Slab = null,
    next_slab_size: usize = initial_slab_size,
    free_bins: [num_bins]?*FreeNode = @splat(null),
    free_mask: u32 = 0,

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
        self.free_bins = @splat(null);
        self.free_mask = 0;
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

    inline fn freeBin(len: usize) ?u5 {
        if (len < min_pooled_len or len > max_pooled_len) return null;
        const bit: usize = (@bitSizeOf(usize) - 1) - @clz(len);
        const half: usize = @as(usize, 3) << @intCast(bit - 1);
        const idx: usize = (bit - 5) * 2 + @intFromBool(len >= half) - 1;
        return @intCast(idx);
    }

    inline fn allocBin(len: usize) ?u5 {
        if (len < 32 or len > max_pooled_len) return null;
        if (len <= min_pooled_len) return 0;
        const lower = freeBin(len - 1) orelse return null;
        return lower + 1;
    }

    fn binSize(bin: u5) usize {
        const b: usize = bin;
        return if ((b & 1) == 0)
            @as(usize, 3) << @intCast((b >> 1) + 4)
        else
            @as(usize, 2) << @intCast((b >> 1) + 5);
    }

    fn pushBin(self: *Self, slab: *Slab, ptr: [*]u8, bin: u5) void {
        const node: *FreeNode = @ptrCast(@alignCast(ptr));
        const bin_head = self.free_bins[bin];
        const slab_head = slab.pooled;
        node.* = .{
            .prev_bin = null,
            .next_bin = bin_head,
            .prev_slab = null,
            .next_slab = slab_head,
            .bin = bin,
        };
        if (bin_head) |h| h.prev_bin = node;
        self.free_bins[bin] = node;
        self.free_mask |= @as(u32, 1) << bin;
        if (slab_head) |h| h.prev_slab = node;
        slab.pooled = node;
    }

    fn unlinkNode(self: *Self, slab: *Slab, node: *FreeNode) void {
        const bin: u5 = @intCast(node.bin);
        if (node.prev_bin) |p| p.next_bin = node.next_bin else self.free_bins[bin] = node.next_bin;
        if (node.next_bin) |n| n.prev_bin = node.prev_bin;
        if (self.free_bins[bin] == null) self.free_mask &= ~(@as(u32, 1) << bin);
        if (node.prev_slab) |p| p.next_slab = node.next_slab else slab.pooled = node.next_slab;
        if (node.next_slab) |n| n.prev_slab = node.prev_slab;
    }

    fn unlinkSlabPooled(self: *Self, slab: *Slab) void {
        var cur = slab.pooled;
        while (cur) |node| {
            const next = node.next_slab;
            const bin: u5 = @intCast(node.bin);
            if (node.prev_bin) |p| p.next_bin = node.next_bin else self.free_bins[bin] = node.next_bin;
            if (node.next_bin) |n| n.prev_bin = node.prev_bin;
            if (self.free_bins[bin] == null) self.free_mask &= ~(@as(u32, 1) << bin);
            cur = next;
        }
        slab.pooled = null;
    }

    fn popFromBin(self: *Self, bin: u5, align_mask: usize) ?[*]u8 {
        var cur = self.free_bins[bin];
        var scanned: usize = 0;
        while (cur) |node| : (scanned += 1) {
            if ((@intFromPtr(node) & align_mask) == 0) {
                const ptr: [*]u8 = @ptrCast(node);
                const slab = slabOf(ptr);
                self.unlinkNode(slab, node);
                slab.live += 1;
                return ptr;
            }
            if (scanned + 1 >= bin_scan_limit) return null;
            cur = node.next_bin;
        }
        return null;
    }

    fn tryPopBin(self: *Self, len: usize, eff_align: usize) ?[*]u8 {
        const bin = allocBin(len) orelse return null;
        const avail = self.free_mask & (@as(u32, 0b11) << bin);
        if (avail == 0) return null;
        const align_mask = eff_align - 1;
        if ((avail & (@as(u32, 1) << bin)) != 0) {
            if (self.popFromBin(bin, align_mask)) |ptr| return ptr;
        }
        if (bin + 1 < num_bins and (avail & (@as(u32, 1) << (bin + 1))) != 0) {
            if (self.popFromBin(bin + 1, align_mask)) |ptr| return ptr;
        }
        return null;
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
            .pooled = null,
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
            if (self.current) |old| {
                if (old.live == 0) {
                    self.unlinkSlabPooled(old);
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
        if (self.free_mask != 0) {
            if (self.tryPopBin(len, eff_align)) |ptr| return ptr;
        }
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
        if (slab.live == 0) {
            self.unlinkSlabPooled(slab);
            if (slab == self.current) {
                slab.offset = slab_header_len;
                return;
            }
            if (slab.prev) |prev| prev.next = slab.next else self.slabs = slab.next;
            if (slab.next) |next| next.prev = slab.prev;
            self.backing.free(slab.mem);
            return;
        }
        const base = @intFromPtr(slab.mem.ptr);
        const start = @intFromPtr(memory.ptr);
        if (start + memory.len == base + slab.offset) {
            slab.offset = (start - tag_size) - base;
            return;
        }
        if (freeBin(memory.len)) |bin| self.pushBin(slab, memory.ptr, bin);
    }
};

test "SlabPool allocates, aligns, resizes, reclaims retired slabs, and deinitializes cleanly" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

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

    const big = try a.alloc(u8, 1200 * 1024);
    @memset(big, 0xAB);
    a.free(big);

    for (blocks.items, 0..) |slice, i| {
        try std.testing.expectEqual(@as(u8, @truncate(i)), slice[0]);
        a.free(slice);
    }
    try std.testing.expect(pool.current != null);
    try std.testing.expectEqual(@as(usize, 0), pool.current.?.live);
    try std.testing.expect(pool.slabs == pool.current);
    try std.testing.expect(pool.current.?.next == null);
    try std.testing.expectEqual(@as(u32, 0), pool.free_mask);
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

    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize)));
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, std.math.maxInt(usize) - 64));
}

test "SlabPool in-place tail resize, non-tail shrink/reject, remap, 64B align, and OOM" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    const aligned64 = try a.alignedAlloc(u8, .fromByteUnits(64), 128);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(aligned64.ptr) % 64);

    const tail = try a.alloc(u8, 64);
    @memset(tail, 0x55);
    try std.testing.expect(a.resize(tail, 192));
    const grown = tail.ptr[0..192];
    try std.testing.expect(a.resize(grown, 96));
    const remapped = a.remap(grown[0..96], 160) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(tail.ptr), @intFromPtr(remapped.ptr));
    try std.testing.expectEqual(@as(u8, 0x55), remapped[0]);

    try std.testing.expect(a.resize(aligned64, 64));
    try std.testing.expect(!a.resize(aligned64[0..64], 256));
    try std.testing.expect(a.remap(aligned64[0..64], 256) == null);

    a.free(remapped);
    a.free(aligned64[0..64]);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var oom_pool = SlabPool.init(failing.allocator());
    defer oom_pool.deinit();
    try std.testing.expectError(error.OutOfMemory, oom_pool.allocator().alloc(u8, 128));
}

test "SlabPool frees an empty current slab when a larger request replaces it" {
    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    const first = try a.alloc(u8, 1024);
    const first_slab = pool.current.?;
    a.free(first);
    try std.testing.expectEqual(@as(usize, 0), first_slab.live);

    const second = try a.alloc(u8, 48 * 1024);
    defer a.free(second);
    @memset(second, 0xCD);
    try std.testing.expect(pool.current.? == pool.slabs.?);
    try std.testing.expect(pool.slabs.?.next == null);
    try std.testing.expectEqual(@as(usize, 1), pool.current.?.live);

    const third = try a.alloc(u8, 100 * 1024);
    defer a.free(third);
    try std.testing.expect(pool.slabs.?.next != null);
    try std.testing.expectEqual(@as(u8, 0xCD), second[second.len - 1]);
}

test "SlabPool tail-rewinds and recycles interior frees without dangling pointers" {
    for (0..65538) |n| {
        if (SlabPool.freeBin(n)) |b| {
            try std.testing.expect(SlabPool.binSize(b) <= n);
            if (b + 1 < SlabPool.num_bins) try std.testing.expect(n < SlabPool.binSize(b + 1));
        }
        if (SlabPool.allocBin(n)) |b| {
            try std.testing.expect(SlabPool.binSize(b) >= n);
            if (b > 0) try std.testing.expect(SlabPool.binSize(b - 1) < n);
        }
    }

    var pool = SlabPool.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    const anchor = try a.alloc(u8, 128);
    const off_after_anchor = pool.current.?.offset;
    for (0..32) |_| {
        const tmp = try a.alloc(u8, 1024);
        @memset(tmp, 0xAA);
        a.free(tmp);
    }
    try std.testing.expectEqual(off_after_anchor, pool.current.?.offset);
    try std.testing.expectEqual(@as(u32, 0), pool.free_mask);

    const mid = try a.alloc(u8, 1024);
    const tail = try a.alloc(u8, 256);
    const mid_addr = @intFromPtr(mid.ptr);
    a.free(mid);
    try std.testing.expect(pool.free_mask != 0);
    const reused = try a.alloc(u8, 768);
    try std.testing.expectEqual(mid_addr, @intFromPtr(reused.ptr));
    try std.testing.expectEqual(@as(u32, 0), pool.free_mask);

    const unaligned = try a.alloc(u8, 512);
    const pin = try a.alloc(u8, 64);
    a.free(unaligned);
    const high_align = try a.alignedAlloc(u8, .fromByteUnits(64), 512);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(high_align.ptr) % 64);

    const big = try a.alloc(u8, 48 * 1024);
    defer a.free(big);
    a.free(reused);
    a.free(tail);
    a.free(pin);
    a.free(high_align);
    a.free(anchor);
    try std.testing.expectEqual(@as(u32, 0), pool.free_mask);
    try std.testing.expect(pool.slabs == pool.current);
    try std.testing.expect(pool.current.?.next == null);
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
