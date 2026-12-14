//! Bounded exact-byte Keccak-256 verification cache for EVMC message execution.
//!
//! Standard EVMC v12 `vm->execute()` supplies `(code, code_size)` without a digest
//! and permits arbitrary pointer reuse, in-place mutation, `DELEGATECALL`/`CALLCODE`
//! code aliasing, and EIP-7702 delegation. This cache never keys off addresses,
//! pointers, or host callbacks. Every occupied slot owns a zero-padded copy of the
//! bytecode paired with its cryptographic digest:
//!
//!   Invariant: slot.len == 0  or  slot.digest == keccak256(slot.bytes[0..slot.len])
//!
//! A hit requires BOTH `slot.len == code.len` AND full byte-for-byte equality
//! (`std.mem.eql(u8, slot.bytes[0..slot.len], code)`), so selector collisions can
//! only cause misses and never stale or forged digests.

const std = @import("std");
const evm = @import("evm");

/// Trailing zero bytes required by Tier 0 sentinel-padded execution (`Database.code_pad_len`).
pub const pad_len: usize = evm.Database.code_pad_len;

/// Result of resolving a bytecode digest through `CodeDigestCache`.
pub const ResolvedDigest = struct {
    /// Cryptographic Keccak-256 digest of the input bytes.
    digest: [32]u8,
    /// Owned zero-padded copy valid ONLY until the next mutation of the cache.
    /// Callers must never retain this slice across host callbacks or re-entry.
    padded: ?[:0]const u8 = null,
};

/// 4-way set-associative exact-byte digest cache with strict byte-budget eviction.
pub const CodeDigestCache = struct {
    const Self = @This();

    /// EIP-170 deployed contract code ceiling; larger inputs bypass the cache.
    pub const max_code_len: usize = 24_576;
    /// Number of associative sets (power of two).
    pub const num_sets: usize = 64;
    /// Associativity per set (`64 * 4 = 256` resident contracts max).
    pub const ways: usize = 4;
    /// Hard ceiling on total cached bytecode bytes (excluding 33-byte zero pads).
    pub const max_bytes: usize = 1024 * 1024;

    const Slot = struct {
        fingerprint: u64 = 0,
        digest: [32]u8 = @splat(0),
        bytes: ?[:0]const u8 = null,
        len: u16 = 0,
        referenced: bool = false,
    };

    const Set = struct {
        slots: [ways]Slot = @splat(.{}),
        hand: u2 = 0,
    };

    allocator: std.mem.Allocator,
    sets: ?*[num_sets]Set = null,
    total_bytes: usize = 0,
    evict_cursor: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Self) void {
        if (self.sets) |sets| {
            for (sets) |*set| {
                for (&set.slots) |*slot| self.clearSlot(slot);
            }
            self.allocator.destroy(sets);
            self.sets = null;
        }
        evm.invariant.assert(self.total_bytes == 0, "CodeDigestCache.deinit: leaked tracked bytes");
    }

    /// O(1) non-cryptographic selector fingerprint reading at most 128 bytes.
    /// Collisions affect performance only; exact byte equality guards every hit.
    pub fn fingerprint(code: []const u8) u64 {
        if (code.len <= 128) return std.hash.Wyhash.hash(@intCast(code.len), code);
        const span = code.len - 32;
        const q1 = span / 3;
        const q2 = (span * 2) / 3;
        var hasher = std.hash.Wyhash.init(@intCast(code.len));
        hasher.update(code[0..32]);
        hasher.update(code[q1 .. q1 + 32]);
        hasher.update(code[q2 .. q2 + 32]);
        hasher.update(code[span..code.len]);
        return hasher.final();
    }

    /// Return the exact digest of `code`, caching verified copies up to `max_code_len`.
    pub fn resolve(
        self: *Self,
        code: []const u8,
        comptime hashFn: fn ([]const u8) [32]u8,
    ) ResolvedDigest {
        if (code.len == 0 or code.len > max_code_len) return .{ .digest = hashFn(code) };
        const fp = fingerprint(code);
        const set_idx: usize = @intCast(fp & (num_sets - 1));
        return self.resolveInSet(set_idx, fp, code, hashFn);
    }

    /// Resolve `code` inside an explicit set (used directly by collision tests).
    pub fn resolveInSet(
        self: *Self,
        set_idx: usize,
        fp: u64,
        code: []const u8,
        comptime hashFn: fn ([]const u8) [32]u8,
    ) ResolvedDigest {
        if (set_idx >= num_sets or code.len == 0 or code.len > max_code_len) {
            return .{ .digest = hashFn(code) };
        }
        if (self.sets) |sets| {
            const set = &sets[set_idx];
            for (&set.slots) |*slot| {
                if (slot.len == code.len and slot.fingerprint == fp) {
                    if (slot.bytes) |buf| {
                        if (std.mem.eql(u8, buf, code)) {
                            slot.referenced = true;
                            self.hits += 1;
                            return .{ .digest = slot.digest, .padded = buf };
                        }
                    }
                }
            }
        }
        self.misses += 1;
        const digest = hashFn(code);
        const padded = self.insert(set_idx, fp, code, digest);
        return .{ .digest = digest, .padded = padded };
    }

    fn clearSlot(self: *Self, slot: *Slot) void {
        if (slot.bytes) |buf| {
            evm.invariant.assert(self.total_bytes >= slot.len, "CodeDigestCache: total_bytes underflow");
            self.total_bytes -= slot.len;
            self.allocator.free(buf.ptr[0 .. buf.len + pad_len]);
            slot.* = .{};
        }
    }

    fn ensureSets(self: *Self) ?*[num_sets]Set {
        if (self.sets) |sets| return sets;
        const allocated = self.allocator.create([num_sets]Set) catch |err| switch (err) {
            error.OutOfMemory => return null,
        };
        allocated.* = @splat(.{});
        self.sets = allocated;
        return allocated;
    }

    fn selectWay(set: *Set) usize {
        for (&set.slots, 0..) |*slot, idx| {
            if (slot.len == 0) return idx;
        }
        var probes: usize = 0;
        while (probes < ways) : (probes += 1) {
            const idx: usize = set.hand;
            set.hand +%= 1;
            if (!set.slots[idx].referenced) return idx;
            set.slots[idx].referenced = false;
        }
        const victim: usize = set.hand;
        set.hand +%= 1;
        return victim;
    }

    fn evictForBudget(self: *Self, sets: *[num_sets]Set, needed: usize) void {
        const total_slots = num_sets * ways;
        for ([_]bool{ false, true }) |ignore_ref| {
            var scanned: usize = 0;
            while (self.total_bytes + needed > max_bytes and scanned < total_slots) : (scanned += 1) {
                const pos = self.evict_cursor;
                self.evict_cursor = (pos + 1) % total_slots;
                const slot = &sets[pos / ways].slots[pos % ways];
                if (slot.len == 0) continue;
                if (!ignore_ref and slot.referenced) {
                    slot.referenced = false;
                    continue;
                }
                self.clearSlot(slot);
                self.evictions += 1;
            }
            if (self.total_bytes + needed <= max_bytes) return;
        }
    }

    fn insert(self: *Self, set_idx: usize, fp: u64, code: []const u8, digest: [32]u8) ?[:0]const u8 {
        const sets = self.ensureSets() orelse return null;
        const set = &sets[set_idx];
        const way = selectWay(set);
        const slot = &set.slots[way];
        if (slot.len != 0) {
            self.clearSlot(slot);
            self.evictions += 1;
        }
        if (self.total_bytes + code.len > max_bytes) self.evictForBudget(sets, code.len);
        if (self.total_bytes + code.len > max_bytes) return null;

        const raw = self.allocator.alloc(u8, code.len + pad_len) catch |err| switch (err) {
            error.OutOfMemory => return null,
        };
        @memcpy(raw[0..code.len], code);
        @memset(raw[code.len..], 0);
        const copy: [:0]const u8 = raw[0..code.len :0];
        slot.* = .{
            .fingerprint = fp,
            .digest = digest,
            .bytes = copy,
            .len = @intCast(code.len),
            .referenced = true,
        };
        self.total_bytes += code.len;
        evm.invariant.assert(self.total_bytes <= max_bytes, "CodeDigestCache: total_bytes exceeds max_bytes");
        return copy;
    }
};

test "CodeDigestCache handles boundaries, single-bit mutations at unsampled offsets, and oversize bypass" {
    const State = struct {
        var hashes: usize = 0;
        fn reference(bytes: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
            return out;
        }
        fn counted(bytes: []const u8) [32]u8 {
            hashes += 1;
            return reference(bytes);
        }
    };

    var cache = CodeDigestCache.init(std.testing.allocator);
    defer cache.deinit();
    State.hashes = 0;

    var buf: [CodeDigestCache.max_code_len + 1]u8 = @splat(0x5a);
    const lengths = [_]usize{ 0, 1, 23, 31, 32, 128, 129, 1024, 8192, CodeDigestCache.max_code_len, CodeDigestCache.max_code_len + 1 };
    for (lengths) |len| {
        const slice = buf[0..len];
        const want = State.reference(slice);
        const before = State.hashes;
        const r1 = cache.resolve(slice, State.counted);
        const r2 = cache.resolve(slice, State.counted);
        try std.testing.expectEqual(want, r1.digest);
        try std.testing.expectEqual(want, r2.digest);
        const expected_hashes: usize = if (len == 0 or len > CodeDigestCache.max_code_len) 2 else 1;
        try std.testing.expectEqual(before + expected_hashes, State.hashes);
        if (len == 0 or len > CodeDigestCache.max_code_len) {
            try std.testing.expect(r1.padded == null);
            continue;
        }
        try std.testing.expect(r2.padded != null);
        for (r2.padded.?.ptr[len .. len + pad_len]) |pad_byte| {
            try std.testing.expectEqual(@as(u8, 0), pad_byte);
        }
        // Mutate an interior byte that lies outside the O(1) 4-window fingerprint on large buffers.
        const pos = if (len > 200) 77 else len / 2;
        buf[pos] ^= 0x80;
        const mutated = cache.resolve(slice, State.counted);
        try std.testing.expectEqual(State.reference(slice), mutated.digest);
        buf[pos] ^= 0x80;
        const restored = cache.resolve(slice, State.counted);
        try std.testing.expectEqual(want, restored.digest);
    }
}

test "CodeDigestCache forced same-set collisions and strict 1 MiB byte-budget eviction" {
    const State = struct {
        fn reference(bytes: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
            return out;
        }
    };

    var cache = CodeDigestCache.init(std.testing.allocator);
    defer cache.deinit();

    // Force 64 distinct 1 KiB payloads into set 0 with identical fingerprint 0xdeadbeef.
    var payload: [1024]u8 = @splat(0xa5);
    for (0..64) |n| {
        payload[500] = @intCast(n);
        const want = State.reference(&payload);
        try std.testing.expectEqual(want, cache.resolveInSet(0, 0xdeadbeef, &payload, State.reference).digest);
        try std.testing.expectEqual(want, cache.resolveInSet(0, 0xdeadbeef, &payload, State.reference).digest);
    }

    // Insert 80 distinct 20 KiB contracts (1.6 MiB > 1 MiB cap) and verify total_bytes <= max_bytes.
    var big: [20 * 1024]u8 = @splat(0x11);
    for (0..80) |n| {
        std.mem.writeInt(u64, big[0..8], n, .little);
        std.mem.writeInt(u64, big[big.len - 8 ..], n ^ 0x5555, .little);
        const want = State.reference(&big);
        const r = cache.resolve(&big, State.reference);
        try std.testing.expectEqual(want, r.digest);
        try std.testing.expect(cache.total_bytes <= CodeDigestCache.max_bytes);
    }
    try std.testing.expect(cache.evictions > 0);
}

test "CodeDigestCache handles OOM gracefully without leaking or failing resolution" {
    const State = struct {
        fn reference(bytes: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
            return out;
        }
    };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var cache = CodeDigestCache.init(failing.allocator());
    defer cache.deinit();

    const code = [_]u8{ 0x60, 0x01, 0x60, 0x02, 0x01, 0x00 };
    const r = cache.resolve(&code, State.reference);
    try std.testing.expectEqual(State.reference(&code), r.digest);
    try std.testing.expect(r.padded == null);
    try std.testing.expectEqual(@as(usize, 0), cache.total_bytes);
}

test "CodeDigestCache seeded fuzz against fresh Keccak-256" {
    const State = struct {
        fn reference(bytes: []const u8) [32]u8 {
            var out: [32]u8 = undefined;
            std.crypto.hash.sha3.Keccak256.hash(bytes, &out, .{});
            return out;
        }
    };

    var cache = CodeDigestCache.init(std.testing.allocator);
    defer cache.deinit();

    var prng = std.Random.DefaultPrng.init(0x2026_1214_c0de_5afe);
    const rng = prng.random();
    var buf: [4096]u8 = @splat(0);
    for (0..1500) |i| {
        const len = rng.intRangeAtMost(usize, 1, buf.len);
        const pos = rng.uintLessThan(usize, len);
        buf[pos] ^= rng.int(u8);
        const slice = buf[0..len];
        const want = State.reference(slice);
        try std.testing.expectEqual(want, cache.resolve(slice, State.reference).digest);
        try std.testing.expectEqual(want, cache.resolve(slice, State.reference).digest);
        try std.testing.expect(cache.total_bytes <= CodeDigestCache.max_bytes);
        if (i % 199 == 198) {
            cache.deinit();
            cache = CodeDigestCache.init(std.testing.allocator);
        }
    }
}
