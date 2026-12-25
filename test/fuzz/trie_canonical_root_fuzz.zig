//! Trie roots against an independent builder that follows Yellow Paper Appendices B to D.
//! The other trie fuzzers compare a trie with itself, so a consistent encoding fault can pass them.
//! `MerkleTrie` references every child by hash, so it gets values of at least 29 bytes, for which
//! no canonical node is embedded in its parent. `trieRoot` gets shorter values as well.
//! Replay: `zig build test-fuzz -Dtest-filter='trie canonical'` (seeds 0..sweep_cases). A failure
//! prints its seed and minimized input; add that input to `corpus`.
const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const Allocator = std.mem.Allocator;

const sweep_cases = 128;
/// Around the 32-byte embedding rule and the 55/56 and 255/256 RLP header steps.
const lengths = [_]usize{ 1, 2, 27, 28, 29, 30, 31, 32, 55, 56, 255, 256 };
const Pair = struct { path: []const u8, value: []const u8 };

fn keccak(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &digest, .{});
    return digest;
}

fn rlp(a: Allocator, base: u8, payload: []const u8) Allocator.Error![]const u8 {
    if (base == 0x80 and payload.len == 1 and payload[0] < 0x80) return payload;
    var out: std.ArrayList(u8) = .empty;
    var rest = payload.len;
    if (rest > 55) {
        while (rest > 0) : (rest /= 256) try out.insert(a, 0, @intCast(rest % 256));
        rest = 55 + out.items.len;
    }
    try out.insert(a, 0, base + @as(u8, @intCast(rest)));
    try out.appendSlice(a, payload);
    return out.items;
}

/// Hex-prefix encoding as an RLP string.
fn compact(a: Allocator, path: []const u8, flag: u8) Allocator.Error![]const u8 {
    const odd = path.len % 2;
    const head = [2]u8{ flag + @as(u8, @intCast(odd)), 0 };
    const padded = try std.mem.concat(a, u8, &.{ head[0 .. 2 - odd], path });
    const out = try a.alloc(u8, padded.len / 2);
    for (out, 0..) |*byte, i| byte.* = padded[2 * i] * 16 + padded[2 * i + 1];
    return rlp(a, 0x80, out);
}

fn child(a: Allocator, pairs: []const Pair) Allocator.Error![]const u8 {
    const encoded = try node(a, pairs);
    if (encoded.len < 32) return encoded;
    return rlp(a, 0x80, try a.dupe(u8, &keccak(encoded)));
}

fn node(a: Allocator, pairs: []const Pair) Allocator.Error![]const u8 {
    const first = pairs[0].path;
    if (pairs.len == 1) {
        const leaf = [_][]const u8{ try compact(a, first, 2), try rlp(a, 0x80, pairs[0].value) };
        return rlp(a, 0xc0, try std.mem.concat(a, u8, &leaf));
    }
    var shared = first.len;
    for (pairs) |pair| {
        shared = @min(shared, pair.path.len);
        while (!std.mem.eql(u8, first[0..shared], pair.path[0..shared])) shared -= 1;
    }
    if (shared > 0) {
        const rest = try a.dupe(Pair, pairs);
        for (rest) |*pair| pair.path = pair.path[shared..];
        const extension = [_][]const u8{ try compact(a, first[0..shared], 0), try child(a, rest) };
        return rlp(a, 0xc0, try std.mem.concat(a, u8, &extension));
    }
    var items: [17][]const u8 = @splat("\x80");
    for (0..16) |nibble| {
        var group: std.ArrayList(Pair) = .empty;
        for (pairs) |pair| {
            if (pair.path.len == 0) items[16] = try rlp(a, 0x80, pair.value);
            if (pair.path.len == 0 or pair.path[0] != nibble) continue;
            try group.append(a, .{ .path = pair.path[1..], .value = pair.value });
        }
        if (group.items.len > 0) items[nibble] = try child(a, group.items);
    }
    return rlp(a, 0xc0, try std.mem.concat(a, u8, &items));
}

fn nibbles(a: Allocator, key: []const u8) Allocator.Error![]u8 {
    const path = try a.alloc(u8, key.len * 2);
    for (path, 0..) |*nibble, i| nibble.* = if (i % 2 == 0) key[i / 2] / 16 else key[i / 2] % 16;
    return path;
}

/// Input: layout byte, then (operation, key, value) records. Odd layouts use 32-byte keys that
/// differ in the last two bytes; even ones use 1 and 2 byte keys, some a prefix of others.
pub fn fuzzCanonicalRoot(_: void, input: []const u8) anyerror!void {
    if (input.len < 1) return;
    var arena = std.heap.ArenaAllocator.init(fuzz_alloc.get());
    defer arena.deinit();
    const a = arena.allocator();
    var trie = evm.trie.MerkleTrie.init(fuzz_alloc.get());
    defer trie.deinit();
    var live: [32]?u8 = @splat(null);
    var i: usize = 1;
    while (i + 3 <= input.len) : (i += 3) {
        const slot = input[i + 1] % 32;
        live[slot] = if (input[i] % 4 == 3) null else input[i + 2];
        var mutable: std.ArrayList(Pair) = .empty;
        var static: std.ArrayList(Pair) = .empty;
        var entries: std.ArrayList(evm.state_root.TrieEntry) = .empty;
        for (live, 0..) |entry, n| {
            const key = try a.create([32]u8);
            key.* = @splat(0xa5);
            key[30] = @intCast(n / 8 * 15);
            key[31] = @intCast(n % 8 * 5);
            const bytes: []const u8 = if (input[0] % 2 == 1) key else key[30..][0..if (n % 8 == 0) 1 else 2];
            const selector = entry orelse {
                if (n == slot) try trie.delete(bytes);
                continue;
            };
            const value = try a.alloc(u8, 256);
            for (value, 0..) |*byte, k| byte.* = selector +% @as(u8, @truncate(k *% 7));
            const long = value[0..lengths[4 + selector % 8]];
            const any = value[0..lengths[selector % 12]];
            if (n == slot) try trie.put(bytes, long);
            try mutable.append(a, .{ .path = try nibbles(a, bytes), .value = long });
            try static.append(a, .{ .path = try nibbles(a, key), .value = any });
            try entries.insert(a, 0, .{ .key = key.*, .value = any });
        }
        const empty = keccak("\x80");
        const root = if (mutable.items.len == 0) empty else keccak(try node(a, mutable.items));
        if (!std.mem.eql(u8, &root, &(trie.root_hash() orelse empty))) return error.MerkleTrieRootMismatch;
        const fixed = if (static.items.len == 0) empty else keccak(try node(a, static.items));
        if (!std.mem.eql(u8, &fixed, &try evm.state_root.trieRoot(a, entries.items))) return error.TrieRootMismatch;
    }
}

/// Drops records, then lowers bytes, while the target returns the same error.
fn shrink(input: []u8, expected: anyerror) []u8 {
    var len = input.len;
    var at: usize = 1;
    while (at + 3 <= len) {
        var shorter: [49]u8 = undefined;
        @memcpy(shorter[0..at], input[0..at]);
        @memcpy(shorter[at .. len - 3], input[at + 3 .. len]);
        if (fails(shorter[0 .. len - 3], expected)) {
            len -= 3;
            @memcpy(input[0..len], shorter[0..len]);
            at = 1;
        } else at += 3;
    }
    for (input[0..len]) |*byte| {
        const original = byte.*;
        for (0..original) |smaller| {
            byte.* = @intCast(smaller);
            if (fails(input[0..len], expected)) break;
        } else byte.* = original;
    }
    return input[0..len];
}

fn fails(input: []const u8, expected: anyerror) bool {
    fuzzCanonicalRoot({}, input) catch |err| return err == expected;
    return false;
}

/// Inputs minimized by `shrink` from faults introduced locally, named by the fault.
const corpus: []const []const u8 = &.{
    &.{ 0, 0, 8, 2, 0, 0, 0 }, // 32-byte node embedded instead of hashed
    &.{ 0, 0, 0, 1, 0, 8, 2 }, // 55-byte payload given a long RLP header
    &.{ 0, 0, 0, 0, 0, 1, 0 }, // extension path flagged as a leaf
    &.{ 0, 0, 16, 0, 0, 17, 0 }, // branch value left out of the encoding
    &.{ 0, 0, 24, 0, 0, 25, 0 }, // splitting a leaf drops its value
    &.{ 0, 0, 24, 0, 0, 0, 0, 3, 0, 0 }, // one-child branch kept after a delete
    &.{ 1, 0, 0, 0, 0, 1, 12, 0, 9, 4, 3, 1, 0 },
};

test "trie canonical: reference reproduces the ethereum/tests puppy root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = [_]Pair{
        .{ .path = try nibbles(a, "do"), .value = "verb" },
        .{ .path = try nibbles(a, "horse"), .value = "stallion" },
        .{ .path = try nibbles(a, "doge"), .value = "coin" },
        .{ .path = try nibbles(a, "dog"), .value = "puppy" },
    };
    var root: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&root, "5991bb8c6514148a29db676a14ac506cd2cd5775ace63c30a4fe457715e9ac84");
    try std.testing.expectEqualSlices(u8, &root, &keccak(try node(a, &pairs)));
}

test "trie canonical: MerkleTrie and trieRoot match the reference after every operation" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzCanonicalRoot), .{ .corpus = corpus });
    for (0..sweep_cases) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var input: [49]u8 = undefined;
        prng.random().bytes(&input);
        fuzzCanonicalRoot({}, &input) catch |err| {
            std.debug.print("seed {d}: {s}: minimized {any}\n", .{ seed, @errorName(err), shrink(&input, err) });
            return err;
        };
    }
}
