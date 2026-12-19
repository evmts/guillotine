//! Reusable backing buffers for frame memory.
//!
//! EVM memory only grows, and Solidity code never frees it, so a long-running frame
//! grows its memory thousands of times. Backing it with the per-call arena makes each
//! growth beyond capacity copy the whole memory into a new block.
//!
//! The pool instead reserves one address range per active call depth, large enough for
//! the configured memory limit (`reservation.zig`). Growth never moves or copies the
//! buffer and never calls an allocator, and a released buffer keeps its pages for the
//! next frame at that depth.
//!
//! On Linux a reservation is inaccessible address space, which costs neither memory
//! nor commit charge, and the memory that grows into it commits pages as it needs
//! them (`Reservation.commit`). A call chain 1,024 frames deep is charged for what
//! its frames write, not for 1,025 times the memory limit, so it runs on a host with
//! strict overcommit or a data-segment limit. When the host refuses a commit, the
//! frame that needed it fails with `error.OutOfMemory`. Elsewhere the reservation is
//! writable from the start and the OS commits its pages lazily as they are touched.
//!
//! What a pool holds on to is bounded three ways:
//! - `release` unmaps a nested buffer that touched more than `nested_retain_limit`.
//! - `release` keeps at most `max_retained_buffers` free buffers and unmaps the rest.
//! - `trim`, called at transaction end, returns to the OS the part of a large kept
//!   buffer that the transaction just ended did not use (decommitting it on Linux,
//!   unmapping the buffer elsewhere). Pages the transaction did use stay resident, so
//!   a workload that needs the same memory every transaction never faults them back
//!   in; memory left by one unusually large transaction is returned after the next
//!   one.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../log.zig");
const invariant = @import("../internal/invariant.zig");
pub const Reservation = @import("reservation.zig").Reservation;

pub fn FrameMemoryPool(comptime memory_limit: usize) type {
    return struct {
        const Self = @This();

        /// Largest memory limit the pool reserves address space for.
        const max_reservable = 64 * 1024 * 1024;

        /// The pool needs address space to reserve: a 64-bit target with an OS.
        /// Elsewhere frames fall back to arena-backed memory.
        pub const enabled = Reservation.supported and memory_limit <= max_reservable;

        /// Bytes reserved per buffer. Memory never exceeds `memory_limit`, so a buffer
        /// never outgrows its reservation.
        pub const reserve = std.mem.alignForward(usize, memory_limit + 1, Reservation.granule);

        /// A nested frame's buffer is unmapped on release when the frame touched more
        /// than this. It bounds the memory a deep call chain leaves resident. The
        /// outermost frame's buffer is kept until `trim`. `trim` also keeps this many
        /// leading bytes of a large buffer.
        pub const nested_retain_limit = 256 * 1024;

        /// Most free buffers kept after release. A deep call chain that unwinds
        /// unmaps every free buffer beyond this.
        pub const max_retained_buffers = 8;

        /// `trim` shrinks a kept buffer that holds more than this.
        pub const trim_threshold = 1024 * 1024;

        /// One reserved buffer.
        const Slot = struct {
            reservation: Reservation,
            /// Most bytes any frame has touched since the pages were last returned to
            /// the OS: an upper bound on what is resident.
            dirty: usize,
            /// Most bytes any frame has touched since the last `trim`: what the
            /// current transaction used.
            recent: usize,

            /// Bytes this buffer costs the host: its committed prefix where pages are
            /// committed on demand, the bytes touched elsewhere.
            fn held(slot: *const Slot) usize {
                return @max(slot.dirty, slot.reservation.committed());
            }
        };

        allocator: std.mem.Allocator,
        /// Buffers `[0..in_use]` belong to live frames; the rest are free.
        buffers: std.ArrayList(*Slot),
        in_use: usize,
        /// Set on any pool mutation; cleared once `trim()` observes all retained
        /// buffers settled so transactions staying in 4 KiB `InlineBacking` skip `trim()`.
        needs_trim: bool = false,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator, .buffers = .empty, .in_use = 0 };
        }

        pub fn deinit(self: *Self) void {
            for (self.buffers.items) |slot| self.destroy(slot);
            self.buffers.deinit(self.allocator);
            self.in_use = 0;
        }

        fn destroy(self: *Self, slot: *Slot) void {
            slot.reservation.unmap();
            self.allocator.destroy(slot);
        }

        /// Unmap the free buffer at `index`. Moves the last buffer into its place, so
        /// `index` must be at least `in_use`.
        fn destroyAt(self: *Self, index: usize) void {
            invariant.assert(index >= self.in_use and index < self.buffers.items.len, "destroyAt: index not free");
            const slot = self.buffers.items[index];
            const last = self.buffers.items.len - 1;
            self.buffers.items[index] = self.buffers.items[last];
            self.buffers.items.len = last;
            self.destroy(slot);
        }

        /// True when a pre-mapped reservation sits free in the pool and can be reused
        /// without any system call.
        pub inline fn hasFree(self: *const Self) bool {
            return self.in_use < self.buffers.items.len;
        }

        /// Adopt a reservation that a frame upgraded into past its inline buffer.
        /// Keeps it for reuse when the pool has room and the frame did not overshoot
        /// the nested retention limit; otherwise unmaps it immediately.
        pub fn adopt(self: *Self, reservation: Reservation, touched: usize, nested: bool) void {
            invariant.assert(self.in_use <= self.buffers.items.len, "FrameMemoryPool.adopt: in_use exceeds buffers");
            var owned = reservation;
            if ((nested and touched > nested_retain_limit) or (self.buffers.items.len - self.in_use >= max_retained_buffers)) {
                owned.unmap();
                return;
            }
            self.buffers.ensureUnusedCapacity(self.allocator, 1) catch {
                owned.unmap();
                return;
            };
            const slot = self.allocator.create(Slot) catch {
                owned.unmap();
                return;
            };
            owned.dirty = @max(owned.dirty, touched);
            owned.list.items.len = 0;
            slot.* = .{ .reservation = owned, .dirty = touched, .recent = touched };
            self.buffers.appendAssumeCapacity(slot);
            self.needs_trim = true;
            invariant.assert(self.buffers.items.len - self.in_use <= max_retained_buffers, "adopt: free > max");
        }

        /// Take an empty buffer that can grow in place to the whole memory limit.
        /// Grow it with `Reservation.commit` before writing past its capacity.
        pub fn acquire(self: *Self) error{OutOfMemory}!*std.ArrayList(u8) {
            if (self.in_use == self.buffers.items.len) {
                try self.buffers.ensureUnusedCapacity(self.allocator, 1);
                const slot = try self.allocator.create(Slot);
                errdefer self.allocator.destroy(slot);
                slot.* = .{ .reservation = try Reservation.map(reserve), .dirty = 0, .recent = 0 };
                self.buffers.appendAssumeCapacity(slot);
            }
            const slot = self.buffers.items[self.in_use];
            self.in_use += 1;
            self.needs_trim = true;
            slot.reservation.list.items.len = 0;
            invariant.assert(self.in_use <= self.buffers.items.len, "FrameMemoryPool.acquire: in_use exceeds buffers");
            invariant.assert(slot.reservation.reserved == reserve, "FrameMemoryPool.acquire: reserve mismatch");
            return &slot.reservation.list;
        }

        /// Return a buffer to the pool. Returns false when the buffer did not come from
        /// this pool; the caller then owns its cleanup.
        ///
        /// Frames end in the reverse order they start, so the buffer is the last live
        /// one and the first comparison finds it.
        pub fn release(self: *Self, buffer: *std.ArrayList(u8)) bool {
            var index = self.in_use;
            while (index > 0) {
                index -= 1;
                const slot = self.buffers.items[index];
                if (&slot.reservation.list != buffer) continue;

                const last_in_use = self.in_use - 1;
                self.buffers.items[index] = self.buffers.items[last_in_use];
                self.buffers.items[last_in_use] = slot;
                self.in_use = last_in_use;

                const touched = buffer.items.len;
                slot.reservation.dirty = @max(slot.reservation.dirty, touched);
                buffer.items.len = 0;
                slot.dirty = @max(slot.dirty, touched);
                slot.recent = @max(slot.recent, touched);
                self.needs_trim = true;
                if (last_in_use > 0 and touched > nested_retain_limit) {
                    self.destroyAt(last_in_use);
                } else if (self.buffers.items.len - self.in_use > max_retained_buffers) {
                    // Unmap the last free buffer. It is never the outermost buffer at
                    // index 0 here, because more than one buffer is free.
                    self.destroyAt(self.buffers.items.len - 1);
                }
                invariant.assert(self.buffers.items.len - self.in_use <= max_retained_buffers, "release: free > max");
                return true;
            }
            return false;
        }

        /// Return the memory of large free buffers to the OS. Call at transaction end.
        ///
        /// The first free buffer (the outermost frame's, once every frame has returned)
        /// is kept. When it holds more than `trim_threshold` bytes, the part past what
        /// the ending transaction touched (and past the first `nested_retain_limit`
        /// bytes) is decommitted: its pages and its commit charge go back to the OS.
        /// Where the target cannot decommit, or the kernel refuses, the buffer is
        /// unmapped instead and the next `acquire` maps a fresh one. A buffer the
        /// transaction used in full is left alone: the next transaction of the same
        /// size reuses its pages without a page fault. Other free buffers that touched
        /// more than `nested_retain_limit` are unmapped. Live buffers are never
        /// touched.
        pub fn trim(self: *Self) void {
            invariant.assert(self.in_use <= self.buffers.items.len, "FrameMemoryPool.trim: in_use exceeds buffers");
            if (!self.needs_trim) return;
            var still_needs_trim = self.in_use != 0;
            var index = self.buffers.items.len;
            while (index > self.in_use) {
                index -= 1;
                const slot = self.buffers.items[index];
                const used = slot.recent;
                slot.recent = 0;
                if (index != self.in_use) {
                    if (slot.dirty > nested_retain_limit) self.destroyAt(index);
                    continue;
                }
                const held = slot.held();
                if (held <= trim_threshold) continue;
                const keep = std.mem.alignForward(usize, @max(used, nested_retain_limit), std.heap.pageSize());
                if (held <= keep) {
                    if (used > 0) still_needs_trim = true;
                    continue;
                }
                if (!slot.reservation.decommit(keep)) {
                    log.debug("Frame memory pool: unmapping a {d}-byte buffer it could not shrink", .{held});
                    self.destroyAt(index);
                    continue;
                }
                slot.dirty = @min(slot.dirty, keep);
                if (slot.held() > trim_threshold) still_needs_trim = true;
            }
            self.needs_trim = still_needs_trim;
        }
    };
}

test {
    _ = @import("reservation.zig");
}

test "pool reuses buffers and each can grow to the whole memory limit" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    const outer = try pool.acquire();
    try std.testing.expect(Pool.reserve > 0xFFFFFF);
    try std.testing.expectEqual(Pool.reserve, Reservation.of(outer).reserved);
    try std.testing.expectEqual(@as(usize, 0), outer.items.len);
    try Reservation.commit(outer, 64);
    outer.items.len = 64;
    @memset(outer.items, 0xAA);

    const inner = try pool.acquire();
    try std.testing.expect(inner != outer);
    try std.testing.expectEqual(@as(usize, 2), pool.in_use);
    // The limit itself fits; the address of an outer frame's bytes is unaffected.
    const start = outer.items.ptr;
    try Reservation.commit(inner, 0xFFFFFF);
    try std.testing.expect(inner.capacity >= 0xFFFFFF);
    try std.testing.expectEqual(start, outer.items.ptr);
    try std.testing.expectEqual(@as(u8, 0xAA), outer.items[63]);

    try std.testing.expect(pool.release(inner));
    try std.testing.expect(pool.release(outer));
    try std.testing.expectEqual(@as(usize, 0), pool.in_use);

    const again = try pool.acquire();
    try std.testing.expectEqual(@as(usize, 0), again.items.len);
    try std.testing.expect(again == outer or again == inner);
    try std.testing.expect(pool.release(again));
}

test "pool rejects foreign buffers and unmaps large nested buffers" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    var foreign = std.ArrayList(u8).empty;
    try std.testing.expect(!pool.release(&foreign));

    const outer = try pool.acquire();
    const inner = try pool.acquire();
    try Reservation.commit(inner, Pool.nested_retain_limit + 32);
    inner.items.len = Pool.nested_retain_limit + 32;
    try std.testing.expect(pool.release(inner));
    try std.testing.expectEqual(@as(usize, 1), pool.buffers.items.len);
    // A buffer released twice is no longer live: the pool refuses it.
    try std.testing.expect(!pool.release(inner));

    try Reservation.commit(outer, Pool.nested_retain_limit + 32);
    outer.items.len = Pool.nested_retain_limit + 32;
    try std.testing.expect(pool.release(outer));
    try std.testing.expectEqual(@as(usize, 1), pool.buffers.items.len);
    try std.testing.expect(!pool.release(outer));
}

test "pool keeps at most max_retained_buffers free buffers after a deep call chain" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    const depth = Pool.max_retained_buffers * 4;
    var live: [depth]*std.ArrayList(u8) = undefined;
    for (&live) |*buffer| buffer.* = try pool.acquire();
    try std.testing.expectEqual(@as(usize, depth), pool.buffers.items.len);
    try Reservation.commit(live[0], 64);
    live[0].items.len = 64;

    var index: usize = depth;
    while (index > 0) {
        index -= 1;
        try std.testing.expect(pool.release(live[index]));
        try std.testing.expect(pool.buffers.items.len - pool.in_use <= Pool.max_retained_buffers);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.in_use);
    try std.testing.expectEqual(@as(usize, Pool.max_retained_buffers), pool.buffers.items.len);
    // The outermost buffer survives and is handed out first.
    try std.testing.expect(&pool.buffers.items[0].reservation.list == live[0]);
    try std.testing.expect(try pool.acquire() == live[0]);
}

test "buffers released out of order are found and the pool stays consistent" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    const first = try pool.acquire();
    const second = try pool.acquire();
    const third = try pool.acquire();
    try std.testing.expect(pool.release(first));
    try std.testing.expectEqual(@as(usize, 2), pool.in_use);
    try std.testing.expect(!pool.release(first));
    // The two live buffers are still the pool's first two.
    const live = pool.buffers.items[0..pool.in_use];
    try std.testing.expect((&live[0].reservation.list == second and &live[1].reservation.list == third) or
        (&live[0].reservation.list == third and &live[1].reservation.list == second));
    try std.testing.expect(try pool.acquire() == first);
    try std.testing.expect(pool.release(third));
    try std.testing.expect(pool.release(first));
    try std.testing.expect(pool.release(second));
    try std.testing.expectEqual(@as(usize, 0), pool.in_use);
}

test "trim keeps the pages a transaction used and releases them after a smaller one" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    // A large transaction: its pages stay resident through its own trim, so an
    // equally large next transaction reuses them without faulting.
    const outer = try pool.acquire();
    const touched = Pool.trim_threshold * 4;
    try Reservation.commit(outer, touched);
    outer.items.len = touched;
    @memset(outer.items, 0xAA);
    try std.testing.expect(pool.release(outer));
    try std.testing.expectEqual(touched, pool.buffers.items[0].dirty);
    pool.trim();
    try std.testing.expectEqual(@as(usize, 1), pool.buffers.items.len);
    try std.testing.expectEqual(touched, pool.buffers.items[0].dirty);
    try std.testing.expectEqual(@as(usize, 0), pool.buffers.items[0].recent);

    const same_size = try pool.acquire();
    try std.testing.expect(same_size == outer);
    try std.testing.expect(same_size.capacity >= touched);
    same_size.items.len = touched;
    try std.testing.expectEqual(@as(u8, 0xAA), same_size.items[touched - 1]);
    try std.testing.expect(pool.release(same_size));
    pool.trim();
    try std.testing.expectEqual(touched, pool.buffers.items[0].dirty);

    // A small transaction follows: the pages it did not use go back to the OS.
    const small = try pool.acquire();
    small.items.len = 64;
    try std.testing.expect(pool.release(small));
    pool.trim();

    if (Reservation.demand_commit) {
        // The buffer is kept, its tail was decommitted, and the first
        // `nested_retain_limit` bytes stay committed and resident.
        const keep = std.mem.alignForward(usize, Pool.nested_retain_limit, std.heap.pageSize());
        try std.testing.expectEqual(@as(usize, 1), pool.buffers.items.len);
        try std.testing.expect(&pool.buffers.items[0].reservation.list == outer);
        try std.testing.expectEqual(keep, pool.buffers.items[0].dirty);
        try std.testing.expectEqual(keep, outer.capacity);
        const again = try pool.acquire();
        try std.testing.expect(again == outer);
        try Reservation.commit(again, touched);
        again.items.len = touched;
        // A page committed again reads as zero.
        try std.testing.expectEqual(@as(u8, 0), again.items[touched - 1]);
        try std.testing.expectEqual(@as(u8, 0), again.items[keep]);
        try std.testing.expectEqual(@as(u8, 0xAA), again.items[keep - 1]);
        try std.testing.expectEqual(@as(u8, 0xAA), again.items[0]);
        again.items.len = 0;
        try std.testing.expect(pool.release(again));
    } else {
        // A target that cannot decommit unmaps the large buffer.
        try std.testing.expectEqual(@as(usize, 0), pool.buffers.items.len);
        const fresh = try pool.acquire();
        try std.testing.expect(pool.release(fresh));
    }

    // A second trim with nothing large is a no-op.
    const count = pool.buffers.items.len;
    pool.trim();
    try std.testing.expectEqual(count, pool.buffers.items.len);
}

test "trim decommits what a transaction committed beyond what it touched" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled or !Reservation.demand_commit) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    // Growing in small steps doubles the committed prefix past what is touched.
    const outer = try pool.acquire();
    const touched = Pool.trim_threshold * 3;
    var needed: usize = 32;
    while (needed <= touched) : (needed += 32 * 1024) try Reservation.commit(outer, needed);
    try Reservation.commit(outer, touched);
    try std.testing.expect(outer.capacity > touched);
    outer.items.len = touched;
    try std.testing.expect(pool.release(outer));

    pool.trim();
    try std.testing.expectEqual(@as(usize, 1), pool.buffers.items.len);
    try std.testing.expectEqual(touched, outer.capacity);
    try std.testing.expectEqual(touched, pool.buffers.items[0].dirty);
}

test "trim leaves live and small buffers alone and unmaps large extra free buffers" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    const live = try pool.acquire();
    try Reservation.commit(live, Pool.trim_threshold * 2);
    live.items.len = Pool.trim_threshold * 2;
    const small = try pool.acquire();
    const big = try pool.acquire();
    try Reservation.commit(small, 128);
    small.items.len = 128;
    try std.testing.expect(pool.release(big));
    try std.testing.expect(pool.release(small));
    try std.testing.expectEqual(@as(usize, 1), pool.in_use);
    try std.testing.expectEqual(@as(usize, 3), pool.buffers.items.len);

    // Mark the extra free buffer as large, as if a frame had touched it before
    // the retain rule applied.
    for (pool.buffers.items[pool.in_use..]) |slot| {
        if (&slot.reservation.list == big) slot.dirty = Pool.nested_retain_limit + 1;
    }
    pool.trim();
    try std.testing.expectEqual(@as(usize, 1), pool.in_use);
    try std.testing.expectEqual(@as(usize, 2), pool.buffers.items.len);
    try std.testing.expect(&pool.buffers.items[0].reservation.list == live);
    try std.testing.expectEqual(Pool.trim_threshold * 2, live.items.len);
    try std.testing.expect(live.capacity >= Pool.trim_threshold * 2);
    try std.testing.expect(&pool.buffers.items[1].reservation.list == small);
    live.items.len = 0;
    try std.testing.expect(pool.release(live));
}

test "a call chain of 1,025 frames reserves address space without committing it" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    // One buffer per call depth: 1,024 nested calls and the frame that makes them.
    const depth = 1025;
    const page = std.heap.pageSize();
    const residency = try std.testing.allocator.alloc(u8, Pool.reserve / page + 1);
    defer std.testing.allocator.free(residency);
    const live = try std.testing.allocator.alloc(*std.ArrayList(u8), depth);
    defer std.testing.allocator.free(live);
    const faults_before = std.posix.getrusage(std.posix.rusage.SELF).minflt;

    for (live) |*buffer| buffer.* = try pool.acquire();

    // No page of a fresh reservation is resident, and none is committed where
    // pages are committed on demand.
    var resident: usize = 0;
    for (live[0..64]) |buffer| {
        const mapping = buffer.items.ptr[0..Pool.reserve];
        const pages = std.mem.alignForward(usize, mapping.len, page) / page;
        @memset(residency[0..pages], 0);
        try std.posix.mincore(@alignCast(mapping.ptr), mapping.len, residency.ptr);
        for (residency[0..pages]) |state| resident += state & 1;
    }
    try std.testing.expectEqual(@as(usize, 0), resident);
    var committed: usize = 0;
    for (live) |buffer| committed += Reservation.of(buffer).committed();
    try std.testing.expectEqual(@as(usize, 0), committed);

    // Each frame writes one word: one granule per buffer is committed, 64 MiB for
    // the whole chain instead of 1,025 reservations (16 GiB).
    for (live) |buffer| {
        try Reservation.commit(buffer, 32);
        buffer.items.len = 32;
        @memset(buffer.items, 0x5A);
    }
    for (live) |buffer| committed += Reservation.of(buffer).committed();
    if (Reservation.demand_commit) try std.testing.expectEqual(depth * Reservation.granule, committed);
    try std.testing.expect(committed < Pool.reserve * 8);

    var index: usize = depth;
    while (index > 0) {
        index -= 1;
        try std.testing.expectEqual(@as(u8, 0x5A), live[index].items[31]);
        try std.testing.expect(pool.release(live[index]));
    }
    try std.testing.expectEqual(@as(usize, Pool.max_retained_buffers), pool.buffers.items.len);

    // Mapping, using and unmapping the buffers faults a few pages each, not the
    // 4096 pages of each 16 MiB reservation.
    const faults = std.posix.getrusage(std.posix.rusage.SELF).minflt - faults_before;
    try std.testing.expect(faults < depth * 32);
}

test "FrameMemoryPool Wave 8: needs_trim skips settled pool and reclaims after grace tx" {
    const Pool = FrameMemoryPool(0xFFFFFF);
    if (!Pool.enabled) return;
    var pool = Pool.init(std.testing.allocator);
    defer pool.deinit();

    // Fresh pool has needs_trim == false.
    try std.testing.expect(!pool.needs_trim);
    pool.trim();
    try std.testing.expect(!pool.needs_trim);

    // Grow past trim_threshold: release sets needs_trim, first trim keeps pages for grace tx.
    const big = Pool.trim_threshold * 2;
    const buf = try pool.acquire();
    try Reservation.commit(buf, big);
    buf.items.len = big;
    try std.testing.expect(pool.release(buf));
    try std.testing.expect(pool.needs_trim);

    pool.trim();
    // Grace tx retains pages so needs_trim stays true for the follow-up trim.
    try std.testing.expect(pool.needs_trim);

    // Second trim with zero recent use decommits/reclaims and clears needs_trim.
    pool.trim();
    try std.testing.expect(!pool.needs_trim);
}
