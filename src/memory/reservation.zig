//! One reserved address range whose pages are committed on demand.
//!
//! A frame's memory needs a buffer that can grow to the memory limit without ever
//! moving. Mapping the whole limit readable and writable does that, but a host with
//! strict overcommit (`vm.overcommit_memory=2`) or a data-segment limit
//! (`RLIMIT_DATA`) charges every writable private page when it is mapped, touched or
//! not: 1,025 call depths of 16 MiB are 16 GiB of commit charge for a call chain that
//! writes a few words per frame. `MAP_NORESERVE` does not help: strict overcommit
//! ignores it.
//!
//! On Linux a reservation is therefore mapped `PROT_NONE`, which is never charged,
//! and `commit` makes a growing prefix of it readable and writable with `mprotect`.
//! The kernel charges exactly that prefix and can refuse it; a refusal is
//! `error.OutOfMemory`, never a fault. `decommit` gives a tail back by mapping it
//! `PROT_NONE` again, which frees its pages and its charge.
//!
//! The buffer is an `std.ArrayList(u8)` whose `items.ptr` is the start of the range
//! and whose `capacity` is the committed prefix. The start never changes, so
//! pointers into committed memory stay valid across `commit`. Bytes below `capacity`
//! are readable and writable; a page committed for the first time, or again after
//! `decommit`, reads as zero.
//!
//! Other operating systems map the whole range readable and writable at once
//! (`capacity` equals the reservation from the start) and `commit` has nothing to do.
const std = @import("std");
const builtin = @import("builtin");
const invariant = @import("../internal/invariant.zig");

pub const Reservation = struct {
    /// The buffer: `items.ptr` is the start of the range, `capacity` the bytes
    /// committed so far. Only `map`, `commit`, `decommit` and `unmap` change either.
    list: std.ArrayList(u8),
    /// Bytes of address space mapped at `list.items.ptr`. Zero when unmapped.
    reserved: usize,
    /// High-water mark of bytes exposed/written by previous uses of this reservation
    /// since it was mapped or decommitted. Every byte at offset `>= max(list.items.len, dirty)`
    /// is guaranteed zero by the OS kernel and needs neither `@memset` nor page faults.
    dirty: usize = 0,

    /// True when the target can reserve address space at all: a 64-bit address
    /// space and an `mmap`.
    pub const supported = @sizeOf(usize) >= 8 and
        !builtin.cpu.arch.isWasm() and
        builtin.os.tag != .freestanding and
        builtin.os.tag != .windows and
        (builtin.os.tag == .linux or builtin.link_libc);

    /// True when pages are committed as memory grows. False where the whole
    /// reservation is writable from the start.
    pub const demand_commit = builtin.os.tag == .linux;

    /// `commit` grows the committed prefix in multiples of this, and a reservation's
    /// size is a multiple of it. It is a multiple of every page size of the target.
    pub const granule: usize = @max(64 * 1024, std.heap.page_size_max);

    const Page = [*]align(std.heap.page_size_min) u8;

    /// Reserve `size` bytes of address space. `size` must be a multiple of `granule`.
    /// No page is resident afterwards and, with `demand_commit`, none is committed.
    pub fn map(size: usize) error{OutOfMemory}!Reservation {
        if (comptime !supported) return error.OutOfMemory;
        if (size == 0 or size % granule != 0) return error.OutOfMemory;
        const mapping = std.posix.mmap(
            null,
            size,
            if (demand_commit) .{} else .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.OutOfMemory;
        return .{
            .list = .initBuffer(mapping[0..if (demand_commit) 0 else size]),
            .reserved = size,
            .dirty = 0,
        };
    }

    /// Return the address range and every page in it to the OS.
    pub fn unmap(self: *Reservation) void {
        if (comptime !supported) return;
        if (self.reserved == 0) return;
        invariant.assert(self.list.capacity <= self.reserved, "Reservation.unmap: capacity > reserved");
        std.posix.munmap(self.base()[0..self.reserved]);
        self.list = .empty;
        self.reserved = 0;
        self.dirty = 0;
    }

    /// The reservation `list` is the buffer of.
    pub fn of(list: *std.ArrayList(u8)) *Reservation {
        return @fieldParentPtr("list", list);
    }

    /// Bytes the host charges this reservation for: the committed prefix with
    /// `demand_commit`, nothing known elsewhere.
    pub fn committed(self: *const Reservation) usize {
        return if (demand_commit) self.list.capacity else 0;
    }

    /// Make at least the first `required` bytes of `list` readable and writable.
    /// `list` must be the buffer of a `Reservation`. On success
    /// `list.capacity >= required`; the buffer does not move. Fails with
    /// `error.OutOfMemory`, leaving the buffer as it was, when `required` exceeds
    /// the reservation or the host refuses to commit the pages.
    ///
    /// The committed prefix at least doubles, so a memory that grows a word at a
    /// time makes a logarithmic number of system calls. When the host refuses the
    /// doubled size, the smallest sufficient one is tried.
    pub fn commit(list: *std.ArrayList(u8), required: usize) error{OutOfMemory}!void {
        if (required <= list.capacity) return;
        const self = of(list);
        invariant.assert(self.list.capacity <= self.reserved, "Reservation.commit: capacity > reserved");
        if (required > self.reserved) return error.OutOfMemory;
        if (comptime !demand_commit) return error.OutOfMemory;
        const exact = std.mem.alignForward(usize, required, granule);
        const doubled = @min(self.reserved, @max(exact, list.capacity *| 2));
        if (self.protectTo(doubled)) return;
        if (doubled != exact and self.protectTo(exact)) return;
        return error.OutOfMemory;
    }

    /// Give back every committed byte from `keep` on: the pages and their commit
    /// charge. `keep` must be a multiple of the page size. Returns false, changing
    /// nothing, when the target cannot decommit or the kernel refuses.
    pub fn decommit(self: *Reservation, keep: usize) bool {
        if (comptime !demand_commit) return false;
        if (keep >= self.list.capacity) return true;
        if (keep % std.heap.pageSize() != 0) return false;
        // A fresh `PROT_NONE` mapping over the tail. Changing the protection alone
        // would keep the pages and their commit charge.
        const tail: Page = @alignCast(self.base() + keep);
        _ = std.posix.mmap(
            tail,
            self.list.capacity - keep,
            .{},
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
            -1,
            0,
        ) catch return false;
        self.list.capacity = keep;
        self.list.items.len = @min(self.list.items.len, keep);
        self.dirty = @min(self.dirty, keep);
        invariant.assert(self.list.items.len <= self.list.capacity, "Reservation.decommit: len > capacity");
        return true;
    }

    fn base(self: *const Reservation) Page {
        return @alignCast(self.list.items.ptr);
    }

    /// Extend the committed prefix to `target` bytes, a multiple of the page size
    /// above `capacity`. False when the kernel refuses; nothing changed then.
    fn protectTo(self: *Reservation, target: usize) bool {
        invariant.assert(target > self.list.capacity and target <= self.reserved, "protectTo: target out of range");
        invariant.assert(target % std.heap.pageSize() == 0, "Reservation.protectTo: target not page-aligned");
        const first: Page = @alignCast(self.base() + self.list.capacity);
        const len = target - self.list.capacity;
        const protection: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const granted = if (builtin.link_libc)
            std.c.mprotect(@ptrCast(first), len, protection) == 0
        else
            std.os.linux.mprotect(first, len, protection) == 0;
        if (!granted) return false;
        self.list.capacity = target;
        return true;
    }
};

/// Kilobytes of the `field` line of /proc/self/status, for the tests below.
/// `VmData` counts the private writable pages mapped: what strict overcommit
/// charges and `RLIMIT_DATA` limits.
fn procStatusKb(comptime field: []const u8) !usize {
    const linux = std.os.linux;
    const fd_rc = linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.StatusUnavailable;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var buffer: [8192]u8 = undefined;
    var len: usize = 0;
    while (len < buffer.len) {
        const read_rc = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        if (linux.errno(read_rc) != .SUCCESS) return error.StatusUnavailable;
        if (read_rc == 0) break;
        len += read_rc;
    }
    var lines = std.mem.tokenizeScalar(u8, buffer[0..len], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, field ++ ":")) continue;
        var words = std.mem.tokenizeAny(u8, line[field.len + 1 ..], " \t");
        return std.fmt.parseInt(usize, words.next() orelse return error.StatusUnavailable, 10);
    }
    return error.StatusUnavailable;
}

test "a reservation commits nothing until asked and never moves" {
    if (!Reservation.supported) return;
    const size = 16 * 1024 * 1024;
    var reservation = try Reservation.map(size);
    defer reservation.unmap();
    const list = &reservation.list;
    const start = list.items.ptr;
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(size, reservation.reserved);
    try std.testing.expectEqual(if (Reservation.demand_commit) @as(usize, 0) else size, list.capacity);
    try std.testing.expectEqual(@as(usize, 0), reservation.committed());

    try Reservation.commit(list, 32);
    try std.testing.expect(list.capacity >= 32);
    try std.testing.expect(list.capacity % Reservation.granule == 0);
    list.items.len = 32;
    try std.testing.expect(std.mem.allEqual(u8, list.items, 0));
    @memset(list.items, 0xA5);

    // Growing a word at a time doubles the committed prefix: few system calls.
    var commits: usize = 0;
    var needed: usize = 64;
    while (needed <= 1024 * 1024) : (needed += 4096) {
        const before = list.capacity;
        try Reservation.commit(list, needed);
        if (list.capacity != before) commits += 1;
        try std.testing.expect(list.capacity >= needed);
    }
    try std.testing.expect(commits <= 5);

    // The whole reservation can be committed; the start and the old bytes stay.
    try Reservation.commit(list, size);
    try std.testing.expectEqual(size, list.capacity);
    try std.testing.expectEqual(start, list.items.ptr);
    list.items.len = size;
    try std.testing.expectEqual(@as(u8, 0xA5), list.items[31]);
    try std.testing.expectEqual(@as(u8, 0), list.items[32]);
    list.items[size - 1] = 0x7E;
    try std.testing.expectEqual(@as(u8, 0x7E), list.items[size - 1]);

    // One byte more than the reservation is refused and changes nothing.
    try std.testing.expectError(error.OutOfMemory, Reservation.commit(list, size + 1));
    try std.testing.expectEqual(size, list.capacity);
    try std.testing.expectEqual(start, list.items.ptr);
}

test "map refuses sizes that are not whole granules" {
    if (!Reservation.supported) return;
    try std.testing.expectError(error.OutOfMemory, Reservation.map(0));
    try std.testing.expectError(error.OutOfMemory, Reservation.map(Reservation.granule + 1));
    var reservation = try Reservation.map(Reservation.granule);
    try std.testing.expectEqual(&reservation, Reservation.of(&reservation.list));
    reservation.unmap();
    try std.testing.expectEqual(@as(usize, 0), reservation.reserved);
    // A second unmap is a no-op.
    reservation.unmap();
}

test "decommit returns the tail and a later commit reads zero" {
    if (!Reservation.supported) return;
    const size = 4 * 1024 * 1024;
    var reservation = try Reservation.map(size);
    defer reservation.unmap();
    const list = &reservation.list;
    try Reservation.commit(list, size);
    list.items.len = size;
    @memset(list.items, 0xC3);

    const keep = 2 * Reservation.granule;
    if (!Reservation.demand_commit) {
        try std.testing.expect(!reservation.decommit(keep));
        try std.testing.expectEqual(size, list.capacity);
        return;
    }
    // An offset inside a page is refused.
    try std.testing.expect(!reservation.decommit(keep + 1));
    try std.testing.expectEqual(size, list.capacity);

    try std.testing.expect(reservation.decommit(keep));
    try std.testing.expectEqual(keep, list.capacity);
    try std.testing.expectEqual(keep, list.items.len);
    try std.testing.expectEqual(keep, reservation.committed());
    try std.testing.expect(std.mem.allEqual(u8, list.items, 0xC3));
    // Decommitting to at or above the committed prefix is a no-op.
    try std.testing.expect(reservation.decommit(keep));
    try std.testing.expect(reservation.decommit(size));
    try std.testing.expectEqual(keep, list.capacity);

    try Reservation.commit(list, size);
    list.items.len = size;
    try std.testing.expect(std.mem.allEqual(u8, list.items[0..keep], 0xC3));
    try std.testing.expect(std.mem.allEqual(u8, list.items[keep..], 0));
}

test "a reservation is charged for its committed prefix only" {
    if (builtin.os.tag != .linux) return;
    const size = 16 * 1024 * 1024;
    const count = 64;
    var reservations: [count]Reservation = undefined;
    var mapped: usize = 0;
    defer for (reservations[0..mapped]) |*reservation| reservation.unmap();

    // 64 reservations of 16 MiB are 1 GiB of address space and no writable page.
    const data_before = try procStatusKb("VmData");
    while (mapped < count) : (mapped += 1) reservations[mapped] = try Reservation.map(size);
    try std.testing.expect(try procStatusKb("VmData") < data_before + 1024);

    // One word each: one granule of writable pages per reservation.
    for (&reservations) |*reservation| {
        try Reservation.commit(&reservation.list, 32);
        reservation.list.items.len = 32;
        @memset(reservation.list.items, 0x11);
    }
    const data_used = try procStatusKb("VmData") - data_before;
    try std.testing.expect(data_used >= count * Reservation.granule / 1024);
    try std.testing.expect(data_used < count * Reservation.granule / 1024 + 1024);

    // Decommitting gives the charge back.
    for (&reservations) |*reservation| try std.testing.expect(reservation.decommit(0));
    try std.testing.expect(try procStatusKb("VmData") < data_before + 1024);
}

test "a commit the host refuses is OutOfMemory and leaves the buffer usable" {
    if (builtin.os.tag != .linux) return;
    const size = 16 * 1024 * 1024;
    var reservation = try Reservation.map(size);
    defer reservation.unmap();
    const list = &reservation.list;
    try Reservation.commit(list, 64);
    list.items.len = 64;
    @memset(list.items, 0x3C);
    const capacity = list.capacity;

    // A data-segment limit of one page: the kernel refuses every new writable page,
    // as strict overcommit does when the commit limit is reached. Nothing between
    // lowering and restoring the limit allocates.
    const limit = try std.posix.getrlimit(.DATA);
    try std.posix.setrlimit(.DATA, .{ .cur = std.heap.pageSize(), .max = limit.max });
    const refused_large = Reservation.commit(list, size);
    const refused_small = Reservation.commit(list, capacity + 1);
    try std.posix.setrlimit(.DATA, limit);

    try std.testing.expectError(error.OutOfMemory, refused_large);
    try std.testing.expectError(error.OutOfMemory, refused_small);
    try std.testing.expectEqual(capacity, list.capacity);
    try std.testing.expect(std.mem.allEqual(u8, list.items, 0x3C));

    // With the limit restored the same commit succeeds.
    try Reservation.commit(list, size);
    try std.testing.expectEqual(size, list.capacity);
    try std.testing.expect(std.mem.allEqual(u8, list.items, 0x3C));
}
