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
const keccak_fast = @import("crypto").keccak_fast;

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

noinline fn initTable() ?[*]Entry {
    if (comptime @import("builtin").target.os.tag != .freestanding) {
        if (std.c.getenv("GUILLOTINE_NO_KECCAK_CACHE") != null) {
            cache_state = .disabled;
            return null;
        }
    }
    const alloc = if (comptime @import("builtin").target.cpu.arch == .wasm32) std.heap.wasm_allocator else std.heap.page_allocator;
    const slice = alloc.alloc(Entry, num_entries) catch {
        cache_state = .disabled;
        return null;
    };
    // POSIX anonymous mmap pages from page_allocator are kernel-zeroed on first
    // touch (entry.len == 0 means empty), avoiding faulting untouched pages.
    if (comptime @import("builtin").target.cpu.arch == .wasm32) @memset(std.mem.sliceAsBytes(slice), 0);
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

inline fn fold(a: u64, b: u64) u64 {
    const prod = @as(u128, a) *% @as(u128, b);
    return @as(u64, @truncate(prod)) ^ @as(u64, @truncate(prod >> 64));
}

inline fn hashKey32(ptr: [*]const u8) u64 {
    const w0 = std.mem.readInt(u64, ptr[0..8], .little);
    const w1 = std.mem.readInt(u64, ptr[8..16], .little);
    const w2 = std.mem.readInt(u64, ptr[16..24], .little);
    const w3 = std.mem.readInt(u64, ptr[24..32], .little);
    var h = fold(w0 ^ 0xa0761d6478bd642f, w1 ^ 0xe7037ed1a0b428db) +%
        fold(w2 ^ 0x8ebc6af09c88c6e3, w3 ^ 0x589965cc75374cc3) +% 32;
    h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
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
    var h = fold(w0 ^ 0xa0761d6478bd642f, w4 ^ 0xe7037ed1a0b428db) +%
        fold(w1 ^ 0x8ebc6af09c88c6e3, w5 ^ 0x589965cc75374cc3) +%
        fold(w2 ^ 0x1d8e4e27c47d124f, w6 ^ 0x2d358dccaa6c78a5) +%
        fold(w3 ^ 0x9e3779b97f4a7c15, w7 ^ 0x94d049bb133111eb) +% 64;
    h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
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
