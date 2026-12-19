//! Opt-in thread-local bounded direct-mapped Keccak-256 cache for inputs up to
//! 128 bytes (matching `alloy-primitives/keccak-cache-global`: 131,072 entries,
//! inputs <= 128 bytes).
//!
//! Disabled by default (`EvmConfig.enable_keccak_cache = false`). When enabled,
//! the backing table is lazily demand-paged on first use via `page_allocator`,
//! so untouched entries consume zero physical RAM, and every hit verifies full
//! byte-for-byte input equality before returning the cached digest (zero false
//! positives possible). Set `GUILLOTINE_NO_KECCAK_CACHE=1` to bypass at runtime.

const std = @import("std");
const builtin = @import("builtin");
const keccak_fast = @import("crypto").keccak_fast;

const is_wasm = builtin.target.cpu.arch.isWasm();
const use_pthread_cleanup = builtin.link_libc and
    (builtin.target.os.tag.isDarwin() or
        builtin.target.os.tag == .linux or
        builtin.target.os.tag == .freebsd or
        builtin.target.os.tag == .netbsd or
        builtin.target.os.tag == .openbsd);
const PthreadKey = if (builtin.target.os.tag.isDarwin()) c_ulong else c_uint;

extern "c" fn pthread_key_create(
    key: *PthreadKey,
    destructor: ?*const fn (?*anyopaque) callconv(.c) void,
) c_int;
extern "c" fn pthread_setspecific(key: PthreadKey, value: ?*const anyopaque) c_int;

var cleanup_key_state: std.atomic.Value(u8) = .init(0);
var cleanup_key: PthreadKey = 0;

/// Maximum cached input length: 87 bytes covers 32B/64B Solidity mapping keys
/// and 85B CREATE2 preimages while packing each entry into exactly 128 bytes
/// (2 cache lines, power-of-2 indexing stride, zero padding).
pub const max_input_len: usize = 87;
pub const num_entries: usize = 1 << 17; // 131,072 entries (16 MiB demand-paged)
const index_mask: usize = num_entries - 1;

const Entry = struct {
    hash: u64,
    digest: u256 align(8),
    data: [max_input_len]u8,
    len: u8,

    comptime {
        if (@sizeOf(@This()) != 128) @compileError("keccak_cache.Entry must stay 128 bytes (2 cache lines)");
    }
};

const CacheState = enum(u8) {
    uninitialized = 0,
    active = 1,
    disabled = 2,
};

threadlocal var cache_state: CacheState = .uninitialized;
threadlocal var cache_table: ?[*]Entry = null;

inline fn tableAllocator() std.mem.Allocator {
    return if (comptime is_wasm) std.heap.wasm_allocator else std.heap.page_allocator;
}

fn destroyThreadTable(raw: ?*anyopaque) callconv(.c) void {
    const ptr = raw orelse return;
    const entries: [*]Entry = @ptrCast(@alignCast(ptr));
    if (cache_table == entries) {
        cache_table = null;
        cache_state = .uninitialized;
    }
    tableAllocator().free(entries[0..num_entries]);
}

fn ensureCleanupKey() ?PthreadKey {
    if (comptime !use_pthread_cleanup) return null;
    const state = cleanup_key_state.load(.acquire);
    if (state == 2) return cleanup_key;
    if (state == 3) return null;
    if (cleanup_key_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        var key: PthreadKey = 0;
        if (pthread_key_create(&key, destroyThreadTable) == 0) {
            cleanup_key = key;
            cleanup_key_state.store(2, .release);
            return key;
        }
        cleanup_key_state.store(3, .release);
        return null;
    }
    while (cleanup_key_state.load(.acquire) == 1) std.atomic.spinLoopHint();
    return if (cleanup_key_state.load(.acquire) == 2) cleanup_key else null;
}

/// Release the calling thread's cached Keccak table, if allocated.
/// On POSIX platforms with libc this also runs automatically on thread exit.
pub fn deinitThread() void {
    const ptr = cache_table orelse return;
    cache_table = null;
    cache_state = .uninitialized;
    if (comptime use_pthread_cleanup) {
        if (cleanup_key_state.load(.acquire) == 2) {
            _ = pthread_setspecific(cleanup_key, null);
        }
    }
    tableAllocator().free(ptr[0..num_entries]);
}

noinline fn initTable() ?[*]Entry {
    if (comptime builtin.link_libc and builtin.target.os.tag != .freestanding) {
        if (std.c.getenv("GUILLOTINE_NO_KECCAK_CACHE") != null) {
            cache_state = .disabled;
            return null;
        }
    }
    const alloc = tableAllocator();
    const slice = alloc.alloc(Entry, num_entries) catch {
        cache_state = .disabled;
        return null;
    };
    // POSIX anonymous mmap pages from page_allocator are kernel-zeroed on first
    // touch (entry.len == 0 means empty), avoiding faulting untouched pages.
    if (comptime is_wasm) @memset(std.mem.sliceAsBytes(slice), 0);
    if (comptime use_pthread_cleanup) {
        if (ensureCleanupKey()) |key| {
            _ = pthread_setspecific(key, slice.ptr);
        }
    }
    cache_table = slice.ptr;
    cache_state = .active;
    return slice.ptr;
}

inline fn getTable() ?[*]Entry {
    return switch (cache_state) {
        .active => cache_table,
        .disabled => null,
        .uninitialized => initTable(),
    };
}

inline fn hashKey32(ptr: [*]const u8) u64 {
    const w0 = std.mem.readInt(u64, ptr[0..8], .little);
    const w1 = std.mem.readInt(u64, ptr[8..16], .little);
    const w2 = std.mem.readInt(u64, ptr[16..24], .little);
    const w3 = std.mem.readInt(u64, ptr[24..32], .little);
    const mixed = w0 ^ std.math.rotr(u64, w1, 51) ^ std.math.rotr(u64, w2, 35) ^ std.math.rotr(u64, w3, 23);
    const h = (mixed +% 32) *% 0x9e3779b97f4a7c15;
    return h ^ (h >> 31);
}

inline fn hashKey64(ptr: [*]const u8) u64 {
    const w0 = std.mem.readInt(u64, ptr[0..8], .little);
    const w1 = std.mem.readInt(u64, ptr[8..16], .little);
    const w2 = std.mem.readInt(u64, ptr[16..24], .little);
    const w3 = std.mem.readInt(u64, ptr[24..32], .little);
    const w4 = std.mem.readInt(u64, ptr[32..40], .little);
    const w5 = std.mem.readInt(u64, ptr[40..48], .little);
    const w6 = std.mem.readInt(u64, ptr[48..56], .little);
    const w7 = std.mem.readInt(u64, ptr[56..64], .little);
    const mixed = w0 ^ std.math.rotr(u64, w1, 51) ^ std.math.rotr(u64, w2, 35) ^ std.math.rotr(u64, w3, 23) ^
        std.math.rotr(u64, w4, 7) ^ std.math.rotr(u64, w5, 43) ^ std.math.rotr(u64, w6, 17) ^ std.math.rotr(u64, w7, 59);
    const h = (mixed +% 64) *% 0x9e3779b97f4a7c15;
    return h ^ (h >> 31);
}

inline fn eql32(a: [*]const u8, b: [*]const u8) bool {
    const va: @Vector(32, u8) = a[0..32].*;
    const vb: @Vector(32, u8) = b[0..32].*;
    return @reduce(.And, va == vb);
}

inline fn eql64(a: [*]const u8, b: [*]const u8) bool {
    const va0: @Vector(32, u8) = a[0..32].*;
    const vb0: @Vector(32, u8) = b[0..32].*;
    const va1: @Vector(32, u8) = a[32..64].*;
    const vb1: @Vector(32, u8) = b[32..64].*;
    return @reduce(.And, (va0 == vb0) & (va1 == vb1));
}

pub inline fn keccak256Word(input: []const u8) u256 {
    const len = input.len;
    if (len == 0) return keccak_fast.EMPTY_HASH_WORD;
    if (len > max_input_len) {
        @branchHint(.unlikely);
        return keccak_fast.keccak256Word(input);
    }
    const table = getTable() orelse return keccak_fast.keccak256Word(input);
    if (len == 64) {
        const h = hashKey64(input.ptr);
        const entry = &table[@as(usize, @truncate(h)) & index_mask];
        if (entry.len == 64 and entry.hash == h and eql64(&entry.data, input.ptr)) {
            @branchHint(.likely);
            return entry.digest;
        }
        return fillMiss(entry, h, input);
    }
    if (len == 32) {
        const h = hashKey32(input.ptr);
        const entry = &table[@as(usize, @truncate(h)) & index_mask];
        if (entry.len == 32 and entry.hash == h and eql32(&entry.data, input.ptr)) {
            @branchHint(.likely);
            return entry.digest;
        }
        return fillMiss(entry, h, input);
    }
    return lookupGeneral(table, input);
}

/// Direct C-ABI 32-byte cached Keccak-256 helper for Tier 2 JIT fast paths.
pub fn keccak256CachedWord32(input: *const [32]u8, out: *u256) callconv(.c) u32 {
    if (getTable()) |table| {
        const h = hashKey32(input);
        const entry = &table[@as(usize, @truncate(h)) & index_mask];
        if (entry.len == 32 and entry.hash == h and eql32(&entry.data, input)) {
            @branchHint(.likely);
            out.* = entry.digest;
            return 0;
        }
        out.* = fillMiss32(entry, h, input);
        return 0;
    }
    if (comptime keccak_fast.has_direct_word) {
        return keccak_fast.keccak256DirectWord32(input, out);
    }
    out.* = keccak_fast.keccak256Word(input);
    return 0;
}

/// Direct C-ABI 64-byte cached Keccak-256 helper for Tier 2 JIT fast paths.
pub fn keccak256CachedWord64(input: *const [64]u8, out: *u256) callconv(.c) u32 {
    if (getTable()) |table| {
        const h = hashKey64(input);
        const entry = &table[@as(usize, @truncate(h)) & index_mask];
        if (entry.len == 64 and entry.hash == h and eql64(&entry.data, input)) {
            @branchHint(.likely);
            out.* = entry.digest;
            return 0;
        }
        out.* = fillMiss64(entry, h, input);
        return 0;
    }
    if (comptime keccak_fast.has_direct_word) {
        return keccak_fast.keccak256DirectWord64(input, out);
    }
    out.* = keccak_fast.keccak256Word(input);
    return 0;
}

noinline fn fillMiss32(entry: *Entry, h: u64, input: *const [32]u8) u256 {
    var digest: u256 = undefined;
    if (comptime keccak_fast.has_direct_word) {
        _ = keccak_fast.keccak256DirectWord32(input, &digest);
    } else {
        digest = keccak_fast.keccak256Word(input);
    }
    entry.hash = h;
    entry.digest = digest;
    @memcpy(entry.data[0..32], input);
    entry.len = 32;
    return digest;
}

noinline fn fillMiss64(entry: *Entry, h: u64, input: *const [64]u8) u256 {
    var digest: u256 = undefined;
    if (comptime keccak_fast.has_direct_word) {
        _ = keccak_fast.keccak256DirectWord64(input, &digest);
    } else {
        digest = keccak_fast.keccak256Word(input);
    }
    entry.hash = h;
    entry.digest = digest;
    @memcpy(entry.data[0..64], input);
    entry.len = 64;
    return digest;
}

noinline fn fillMiss(entry: *Entry, h: u64, input: []const u8) u256 {
    const digest = keccak_fast.keccak256Word(input);
    entry.hash = h;
    entry.digest = digest;
    @memcpy(entry.data[0..input.len], input);
    entry.len = @intCast(input.len);
    return digest;
}

noinline fn lookupGeneral(table: [*]Entry, input: []const u8) u256 {
    const len = input.len;
    const h = std.hash.Wyhash.hash(len, input);
    const entry = &table[@as(usize, @truncate(h)) & index_mask];
    if (entry.len == @as(u8, @intCast(len)) and entry.hash == h and std.mem.eql(u8, entry.data[0..len], input)) {
        return entry.digest;
    }
    return fillMiss(entry, h, input);
}

test "keccak_cache matches keccak_fast across sizes and repeated hits" {
    const testing = std.testing;
    try testing.expectEqual(keccak_fast.EMPTY_HASH_WORD, keccak256Word(&.{}));

    var buf: [200]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);

    const sizes = [_]usize{ 1, 7, 32, 64, 96, 128, 129, 200 };
    for (sizes) |sz| {
        const slice = buf[0..sz];
        const expected = keccak_fast.keccak256Word(slice);
        // Miss then hit
        try testing.expectEqual(expected, keccak256Word(slice));
        try testing.expectEqual(expected, keccak256Word(slice));
    }

    // Mutate one byte in 32-byte and 64-byte inputs: must never return stale cached value
    var b64: [64]u8 = buf[0..64].*;
    const h1 = keccak256Word(&b64);
    b64[63] ^= 1;
    const h2 = keccak256Word(&b64);
    try testing.expect(h1 != h2);
    try testing.expectEqual(keccak_fast.keccak256Word(&b64), h2);
}

test "keccak256CachedWord32 and keccak256CachedWord64 match keccak_fast across seeded fuzz" {
    const testing = std.testing;
    var prng = std.Random.DefaultPrng.init(0x5761_7665_3130_4B43); // "Wave10KC"
    const rng = prng.random();
    for (0..64) |_| {
        var in32: [32]u8 = undefined;
        rng.bytes(&in32);
        var out32_miss: u256 = 0;
        var out32_hit: u256 = 0;
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord32(&in32, &out32_miss));
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord32(&in32, &out32_hit));
        const want32 = keccak_fast.keccak256Word(&in32);
        try testing.expectEqual(want32, out32_miss);
        try testing.expectEqual(want32, out32_hit);

        in32[rng.uintLessThan(usize, 32)] ^= 0x80;
        var out32_mut: u256 = 0;
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord32(&in32, &out32_mut));
        try testing.expectEqual(keccak_fast.keccak256Word(&in32), out32_mut);

        var in64: [64]u8 = undefined;
        rng.bytes(&in64);
        var out64_miss: u256 = 0;
        var out64_hit: u256 = 0;
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord64(&in64, &out64_miss));
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord64(&in64, &out64_hit));
        const want64 = keccak_fast.keccak256Word(&in64);
        try testing.expectEqual(want64, out64_miss);
        try testing.expectEqual(want64, out64_hit);

        in64[rng.uintLessThan(usize, 64)] ^= 0x01;
        var out64_mut: u256 = 0;
        try testing.expectEqual(@as(u32, 0), keccak256CachedWord64(&in64, &out64_mut));
        try testing.expectEqual(keccak_fast.keccak256Word(&in64), out64_mut);
    }
}
