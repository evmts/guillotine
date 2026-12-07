//! Executable memory for JIT-compiled code.
//!
//! macOS aarch64: one RWX mapping with MAP_JIT. Writes happen with the
//! per-thread JIT write protection disabled; execution needs it enabled.
//! Linux (aarch64, x86_64): `ExecPool` slabs are two mappings of one `memfd`,
//! RW for writing and RX for running, so no page is ever writable and
//! executable at once. A program too large for a slab, and macOS x86_64, map
//! RW, copy, then mprotect to RX.
//! aarch64 always invalidates the instruction cache after writing.

const std = @import("std");
const builtin = @import("builtin");
const invariant = @import("invariant.zig");

const is_macos = builtin.os.tag == .macos;
const is_linux = builtin.os.tag == .linux;
const is_aarch64 = builtin.cpu.arch == .aarch64;

/// True when this target can map executable memory.
pub const supported = (is_macos or is_linux) and (is_aarch64 or builtin.cpu.arch == .x86_64);

/// macOS aarch64 uses MAP_JIT plus per-thread write protection toggling.
const use_map_jit = is_macos and is_aarch64;

extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

/// Zig 0.17 has no `std.posix.mprotect`; `protect` reports these instead.
pub const ProtectError = error{ AccessDenied, OutOfMemory } || std.posix.UnexpectedError;

pub const Error = error{
    UnsupportedPlatform,
    EmptyCode,
} || std.posix.MMapError || ProtectError;

/// Changes the protection of whole pages returned by `mmap`.
fn protect(bytes: []align(std.heap.page_size_min) u8, prot: std.posix.PROT) ProtectError!void {
    invariant.assert(bytes.len > 0, "jit_mem protect: empty mapping");
    invariant.assert(bytes.len % std.heap.page_size_min == 0, "jit_mem protect: mapping not page aligned");
    switch (std.posix.errno(std.posix.system.mprotect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, prot))) {
        .SUCCESS => return,
        .ACCES => return error.AccessDenied,
        .NOMEM => return error.OutOfMemory,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

/// `code_len` rounded up to whole pages. A length within one page of
/// `maxInt(usize)` cannot be rounded and is reported as out of memory.
fn mappedLen(code_len: usize, page: usize) error{OutOfMemory}!usize {
    const padded = std.math.add(usize, code_len, page - 1) catch return error.OutOfMemory;
    return padded - padded % page;
}

/// Slab size for `ExecPool` executable sub-allocation.
const slab_size: usize = 2 * 1024 * 1024;
/// Both AArch64 (`ADR`) and x86-64 (`RIP`-relative) use byte-granular PC-relative
/// addressing, so 64-byte cache-line alignment works on both ISAs and saves 3-10x RSS.
const slab_slot_align: usize = 64;
/// Programs larger than this map their own pages directly.
const max_slab_code: usize = 512 * 1024;
/// Cap on open Linux `memfd` descriptors kept across retired slabs for
/// `FALLOC_FL_PUNCH_HOLE` reclamation so heavy churn cannot exhaust `RLIMIT_NOFILE`.
const max_open_slab_fds: u32 = 512;
const falloc_fl_keep_size: u32 = 0x01;
const falloc_fl_punch_hole: u32 = 0x02;
var open_slab_fds: std.atomic.Value(u32) = .init(0);

/// A reference-counted executable slab shared by small compiled programs.
/// On macOS AArch64, `bytes` is a single `MAP_JIT` RWX mapping guarded by
/// `pthread_jit_write_protect_np`. On Linux, `bytes` is the RX mapping and
/// `write_bytes` is the twin RW mapping over the same anonymous `memfd`
/// (strict W^X without per-contract `mmap`/`mprotect` TLB shootdowns).
/// Keeping `fd` (up to `max_open_slab_fds`) lets evicted slots punch out their
/// interior whole pages via `fallocate(FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE)`
/// even after `retire()` has unmapped `write_bytes`.
pub const ExecSlab = struct {
    allocator: std.mem.Allocator,
    bytes: []align(std.heap.page_size_min) u8,
    write_bytes: ?[]align(std.heap.page_size_min) u8 = null,
    fd: std.posix.fd_t = -1,
    used: usize = 0,
    live: usize = 0,
    retired: bool = false,

    fn destroy(self: *ExecSlab) void {
        invariant.assert(self.live == 0, "ExecSlab destroy: slab still has live allocations");
        invariant.assert(self.retired, "ExecSlab destroy: active slab destroyed before retire");
        if (self.write_bytes) |rw| std.posix.munmap(rw);
        std.posix.munmap(self.bytes);
        if (comptime is_linux) {
            if (self.fd >= 0) {
                _ = std.posix.system.close(self.fd);
                _ = open_slab_fds.fetchSub(1, .monotonic);
            }
        }
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    /// Returns whole 4 KiB pages strictly inside an evicted slab slot back to
    /// Linux shmem while keeping strict W^X (`write_bytes` remains unmapped).
    fn reclaimSlot(self: *ExecSlab, slot: []const u8) void {
        if (comptime !is_linux) return;
        if (self.fd < 0) return;
        const page = std.heap.pageSize();
        const base = @intFromPtr(self.bytes.ptr);
        const start = @intFromPtr(slot.ptr) - base;
        const end = start + slot.len;
        const p_start = std.mem.alignForward(usize, start, page);
        const p_end = end & ~(page - 1);
        if (p_end <= p_start) return;
        _ = std.os.linux.fallocate(
            self.fd,
            falloc_fl_punch_hole | falloc_fl_keep_size,
            @intCast(p_start),
            @intCast(p_end - p_start),
        );
    }

    fn release(self: *ExecSlab) void {
        self.live -= 1;
        if (self.live == 0 and self.retired) self.destroy();
    }

    fn retire(self: *ExecSlab) void {
        if (self.write_bytes) |rw| {
            std.posix.munmap(rw);
            self.write_bytes = null;
        }
        self.retired = true;
        if (self.live == 0) self.destroy();
    }
};

/// True when `ExecPool` can sub-allocate 64-byte-aligned slots inside 2 MiB slabs.
const use_slab_pool = use_map_jit or is_linux;

/// Bump pool of 64-byte-aligned slots inside 2 MiB slabs (macOS AArch64 `MAP_JIT`
/// or Linux dual-mapped `memfd` W^X). Avoids per-program `mmap`/`mprotect`
/// syscalls and page-rounding waste; other targets fall back to `ExecMemory.create`.
pub const ExecPool = struct {
    allocator: std.mem.Allocator,
    active: ?*ExecSlab = null,

    pub fn init(allocator: std.mem.Allocator) ExecPool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ExecPool) void {
        if (self.active) |slab| {
            slab.retire();
            self.active = null;
        }
    }

    fn allocSlab(self: *ExecPool) Error!?*ExecSlab {
        const page = std.heap.pageSize();
        const len = try mappedLen(slab_size, page);
        if (comptime use_map_jit) {
            const raw = try std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true, .EXEC = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true },
                -1,
                0,
            );
            errdefer std.posix.munmap(raw);
            const fresh = self.allocator.create(ExecSlab) catch return error.OutOfMemory;
            fresh.* = .{ .allocator = self.allocator, .bytes = raw };
            return fresh;
        }
        if (comptime is_linux) {
            const fd = std.posix.memfd_createZ("guillotine-jit", std.os.linux.MFD.CLOEXEC) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            var keep_fd = false;
            defer if (!keep_fd) {
                _ = std.posix.system.close(fd);
            };
            const trunc_rc = std.os.linux.ftruncate(fd, @intCast(len));
            if (std.os.linux.errno(trunc_rc) != .SUCCESS) return null;
            const rw = try std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .SHARED },
                fd,
                0,
            );
            errdefer std.posix.munmap(rw);
            const rx = try std.posix.mmap(
                null,
                len,
                .{ .READ = true, .EXEC = true },
                .{ .TYPE = .SHARED },
                fd,
                0,
            );
            errdefer std.posix.munmap(rx);
            const fresh = self.allocator.create(ExecSlab) catch return error.OutOfMemory;
            var slab_fd: std.posix.fd_t = -1;
            if (open_slab_fds.fetchAdd(1, .monotonic) < max_open_slab_fds) {
                slab_fd = fd;
                keep_fd = true;
            } else {
                _ = open_slab_fds.fetchSub(1, .monotonic);
            }
            fresh.* = .{ .allocator = self.allocator, .bytes = rx, .write_bytes = rw, .fd = slab_fd };
            return fresh;
        }
        return null;
    }

    pub fn create(self: *ExecPool, code: []const u8) Error!ExecMemory {
        if (comptime !supported) return error.UnsupportedPlatform;
        if (code.len == 0) return error.EmptyCode;
        if (comptime !use_slab_pool) return ExecMemory.create(code);
        if (code.len > max_slab_code) return ExecMemory.create(code);

        const slot_len = (code.len + slab_slot_align - 1) & ~@as(usize, slab_slot_align - 1);
        const slab = blk: {
            if (self.active) |cur| {
                if (cur.used + slot_len <= cur.bytes.len) break :blk cur;
                cur.retire();
                self.active = null;
            }
            const fresh = (try self.allocSlab()) orelse return ExecMemory.create(code);
            self.active = fresh;
            break :blk fresh;
        };

        const offset = slab.used;
        invariant.assert(slot_len % slab_slot_align == 0, "ExecPool create: slot_len not aligned");
        invariant.assert(!slab.retired, "ExecPool create: allocating from retired slab");
        invariant.assert(offset + slot_len <= slab.bytes.len, "ExecPool create: slot exceeds slab capacity");
        slab.used += slot_len;
        slab.live += 1;
        const dst: []align(slab_slot_align) u8 = @alignCast(slab.bytes[offset .. offset + slot_len]);
        if (comptime use_map_jit) {
            pthread_jit_write_protect_np(0);
            @memcpy(dst[0..code.len], code);
            pthread_jit_write_protect_np(1);
            sys_icache_invalidate(dst.ptr, code.len);
        } else {
            const rw = slab.write_bytes.?[offset .. offset + slot_len];
            @memcpy(rw[0..code.len], code);
            if (comptime is_aarch64) clearCache(@intFromPtr(rw.ptr), @intFromPtr(dst.ptr), code.len);
        }
        return .{ .bytes = dst, .code_len = code.len, .slab = slab };
    }
};

/// A sealed, executable copy of machine code. Owns its pages (or a refcounted slab slot).
pub const ExecMemory = struct {
    bytes: []align(slab_slot_align) u8,
    code_len: usize,
    slab: ?*ExecSlab = null,

    /// Maps executable pages, copies `code` into them, and seals them.
    pub fn create(code: []const u8) Error!ExecMemory {
        if (comptime !supported) return error.UnsupportedPlatform;
        if (code.len == 0) return error.EmptyCode;
        const page = std.heap.pageSize();
        const len = try mappedLen(code.len, page);
        invariant.assert(len >= code.len and len % page == 0, "ExecMemory create: mapped len unaligned or short");

        if (comptime use_map_jit) {
            const bytes = try std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true, .EXEC = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .JIT = true },
                -1,
                0,
            );
            pthread_jit_write_protect_np(0);
            @memcpy(bytes[0..code.len], code);
            pthread_jit_write_protect_np(1);
            sys_icache_invalidate(bytes.ptr, code.len);
            return .{ .bytes = bytes, .code_len = code.len };
        }

        const bytes = try std.posix.mmap(
            null,
            len,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer std.posix.munmap(bytes);
        @memcpy(bytes[0..code.len], code);
        try protect(bytes, .{ .READ = true, .EXEC = true });
        if (comptime is_aarch64) clearCache(@intFromPtr(bytes.ptr), @intFromPtr(bytes.ptr), code.len);
        return .{ .bytes = bytes, .code_len = code.len };
    }

    /// Unmaps the pages or releases the slab slot. Calling it again is a no-op.
    pub fn deinit(self: *ExecMemory) void {
        if (comptime !supported) return;
        if (self.bytes.len == 0) return;
        invariant.assert(self.code_len <= self.bytes.len, "ExecMemory deinit: code_len exceeds mapped bytes");
        if (self.slab) |slab| {
            if (!(slab.live == 1 and slab.retired)) slab.reclaimSlot(self.bytes);
            slab.release();
            self.slab = null;
        } else {
            const aligned: []align(std.heap.page_size_min) u8 = @alignCast(self.bytes);
            std.posix.munmap(aligned);
        }
        self.bytes = &.{};
        self.code_len = 0;
    }

    pub fn ptr(self: *const ExecMemory) [*]const u8 {
        return self.bytes.ptr;
    }
};

/// Instruction cache maintenance for aarch64 Linux (macOS uses sys_icache_invalidate).
/// Cleans D-cache lines on the written RW alias (`rw_start`) and invalidates I-cache
/// lines on the executable RX alias (`rx_start`), separated by inner-shareable barriers.
fn clearCache(rw_start: usize, rx_start: usize, len: usize) void {
    if (comptime !(is_aarch64 and is_linux)) return;
    if (len == 0) return;
    const ctr = asm volatile ("mrs %[ctr], ctr_el0"
        : [ctr] "=r" (-> u64),
    );
    const dline = @as(usize, 4) << @intCast((ctr >> 16) & 0xf);
    const iline = @as(usize, 4) << @intCast(ctr & 0xf);
    const rw_end = rw_start + len;
    var addr = rw_start & ~(dline - 1);
    while (addr < rw_end) : (addr += dline) {
        asm volatile ("dc cvau, %[a]"
            :
            : [a] "r" (addr),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish" ::: .{ .memory = true });
    const rx_end = rx_start + len;
    addr = rx_start & ~(iline - 1);
    while (addr < rx_end) : (addr += iline) {
        asm volatile ("ic ivau, %[a]"
            :
            : [a] "r" (addr),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
}

test "ExecMemory maps, seals, and runs a tiny function" {
    if (comptime !supported) return;
    if (comptime is_aarch64) {
        // movz w0, #42 ; ret
        const words = [_]u32{ 0x52800540, 0xD65F03C0 };
        var mem = try ExecMemory.create(std.mem.sliceAsBytes(&words));
        defer mem.deinit();
        const f: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(mem.ptr()));
        try std.testing.expectEqual(@as(u32, 42), f());
    } else {
        // mov eax, 42 ; ret
        const bytes = [_]u8{ 0xB8, 42, 0, 0, 0, 0xC3 };
        var mem = try ExecMemory.create(&bytes);
        defer mem.deinit();
        const f: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(mem.ptr()));
        try std.testing.expectEqual(@as(u32, 42), f());
    }
}

test "ExecMemory rejects empty code" {
    if (comptime !supported) return;
    try std.testing.expectError(error.EmptyCode, ExecMemory.create(&.{}));
}

test "mappedLen rounds up to whole pages and rejects lengths that overflow" {
    const max = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 4096), try mappedLen(1, 4096));
    try std.testing.expectEqual(@as(usize, 4096), try mappedLen(4096, 4096));
    try std.testing.expectEqual(@as(usize, 8192), try mappedLen(4097, 4096));
    try std.testing.expectEqual(@as(usize, 16384), try mappedLen(1, 16384));
    try std.testing.expectEqual(max - 4095, try mappedLen(max - 4095, 4096));
    try std.testing.expectError(error.OutOfMemory, mappedLen(max - 4094, 4096));
    try std.testing.expectError(error.OutOfMemory, mappedLen(max, 4096));
    try std.testing.expectError(error.OutOfMemory, mappedLen(max, 16384));
}

test "ExecMemory.create reports a length that cannot be page-aligned as out of memory" {
    if (comptime !supported) return;
    // Only the length is inspected before the mapping is refused.
    const byte = [_]u8{0xC3};
    const huge = @as([*]const u8, &byte)[0..std.math.maxInt(usize)];
    try std.testing.expectError(error.OutOfMemory, ExecMemory.create(huge));
}

test "ExecMemory.deinit twice unmaps once" {
    if (comptime !supported) return;
    const code = if (is_aarch64) [_]u8{ 0xC0, 0x03, 0x5F, 0xD6 } else [_]u8{ 0xC3, 0x90, 0x90, 0x90 };
    var mem = try ExecMemory.create(&code);
    try std.testing.expect(mem.bytes.len >= code.len);
    mem.deinit();
    try std.testing.expectEqual(@as(usize, 0), mem.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), mem.code_len);
    mem.deinit();
    try std.testing.expectEqual(@as(usize, 0), mem.bytes.len);
}

test "ExecPool sub-allocates 64-byte-aligned executable slots and releases cleanly" {
    if (comptime !supported) return;
    var pool = ExecPool.init(std.testing.allocator);
    const code1 = if (is_aarch64) std.mem.sliceAsBytes(&[_]u32{ 0x52800540, 0xD65F03C0 }) else &[_]u8{ 0xB8, 42, 0, 0, 0, 0xC3 };
    const code2 = if (is_aarch64) std.mem.sliceAsBytes(&[_]u32{ 0x528000E0, 0xD65F03C0 }) else &[_]u8{ 0xB8, 7, 0, 0, 0, 0xC3 };
    var m1 = try pool.create(code1);
    var m2 = try pool.create(code2);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(m1.ptr()) % slab_slot_align);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(m2.ptr()) % slab_slot_align);
    const f1: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(m1.ptr()));
    const f2: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(m2.ptr()));
    try std.testing.expectEqual(@as(u32, 42), f1());
    try std.testing.expectEqual(@as(u32, 7), f2());
    // Pool deinit before last ExecMemory deinit must keep slab alive until both release.
    pool.deinit();
    try std.testing.expectEqual(@as(u32, 42), f1());
    m1.deinit();
    try std.testing.expectEqual(@as(u32, 7), f2());
    m2.deinit();
}

test "ExecPool reclaims evicted interior pages while preserving surviving neighbor slots" {
    if (comptime !supported) return;
    var pool = ExecPool.init(std.testing.allocator);
    defer pool.deinit();

    // Put a large slot (> 16 KiB) between two small executable functions in the same slab.
    const small = if (is_aarch64) std.mem.sliceAsBytes(&[_]u32{ 0x52800540, 0xD65F03C0 }) else &[_]u8{ 0xB8, 42, 0, 0, 0, 0xC3 };
    const filler = try std.testing.allocator.alloc(u8, 32 * 1024);
    defer std.testing.allocator.free(filler);
    @memset(filler, 0x90);

    var m_before = try pool.create(small);
    defer m_before.deinit();
    var m_mid = try pool.create(filler);
    var m_after = try pool.create(small);
    defer m_after.deinit();

    // Freeing the middle slot punches out its whole interior pages without harming neighbors.
    m_mid.deinit();
    const f_before: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(m_before.ptr()));
    const f_after: *const fn () callconv(.c) u32 = @ptrFromInt(@intFromPtr(m_after.ptr()));
    try std.testing.expectEqual(@as(u32, 42), f_before());
    try std.testing.expectEqual(@as(u32, 42), f_after());
}
