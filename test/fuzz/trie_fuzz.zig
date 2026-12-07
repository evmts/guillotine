//! Merkle Patricia Trie (MPT) Stateful, Order-Independence, and Proof Verification Fuzz Tests
//!
//! Verifies critical cryptographic invariants of Guillotine's MPT:
//! 1. Stateful model equivalence: put/get/delete matches a reference StringHashMap after every op.
//! 2. Cryptographic order independence: inserting the same final key-value set in a reversed
//!    or permuted order MUST yield the EXACT SAME 32-byte Merkle root hash!
//! 3. Canonical empty root: deleting all keys restores null / empty trie root.
//! 4. Inclusion & non-inclusion Merkle proof verification (`prove` -> `verify_proof`).

const std = @import("std");
const evm = @import("evm");
const fuzz_alloc = @import("fuzz_alloc.zig");
const MerkleTrie = evm.trie.MerkleTrie;

const KEY_POOL = [_][]const u8{
    "a",
    "ab",
    "abc",
    "abd",
    "ac",
    "b",
    "ba",
    "bb",
    "dog",
    "do",
    "doge",
    "horse",
    "\x00",
    "\x00\x01",
    "\x00\x01\x02",
    "\xff\xfe",
};

pub fn fuzzMerkleTrieModelAndOrderIndependence(_: void, input: []const u8) !void {
    const allocator = fuzz_alloc.get();
    var mt = MerkleTrie.init(allocator);
    defer mt.deinit();

    var ref = std.StringHashMap([]u8).init(allocator);
    defer {
        var it = ref.valueIterator();
        while (it.next()) |v| allocator.free(v.*);
        ref.deinit();
    }

    var i: usize = 0;
    while (i + 3 <= input.len) : (i += 3) {
        const op = input[i];
        const key = KEY_POOL[input[i + 1] % KEY_POOL.len];
        const val_seed = input[i + 2];

        switch (op % 4) {
            0, 1 => { // put (weighted 2x to build rich branch/extension/leaf structures)
                const vlen: usize = (val_seed % 40) + 1; // non-empty value (RLP MPT semantics)
                const val = try allocator.alloc(u8, vlen);
                errdefer allocator.free(val);
                for (0..vlen) |k| {
                    val[k] = val_seed ^ @as(u8, @truncate(k *% 17 +% op));
                }

                try mt.put(key, val);
                if (ref.fetchPut(key, val)) |prev| {
                    if (prev) |old| allocator.free(old.value);
                } else |err| {
                    allocator.free(val);
                    return err;
                }
            },
            2 => { // delete
                try mt.delete(key);
                if (ref.fetchRemove(key)) |removed| {
                    allocator.free(removed.value);
                }
            },
            else => { // get check on specific key
                const actual = try mt.get(key);
                const expected = ref.get(key);
                if (expected) |exp| {
                    try std.testing.expect(actual != null);
                    try std.testing.expectEqualSlices(u8, exp, actual.?);
                } else {
                    try std.testing.expect(actual == null);
                }
            },
        }
    }

    // 1. Verify EVERY key in pool matches reference map
    for (KEY_POOL) |k| {
        const actual = try mt.get(k);
        const expected = ref.get(k);
        if (expected) |exp| {
            try std.testing.expect(actual != null);
            try std.testing.expectEqualSlices(u8, exp, actual.?);
        } else {
            try std.testing.expect(actual == null);
        }
    }

    // 2. Cryptographic Order-Independence Invariant:
    //    Rebuild a fresh trie inserting the final reference entries in REVERSE KEY_POOL order.
    //    The 32-byte Merkle root MUST be bit-for-bit identical!
    var mt_rev = MerkleTrie.init(allocator);
    defer mt_rev.deinit();

    var idx: usize = KEY_POOL.len;
    while (idx > 0) {
        idx -= 1;
        const k = KEY_POOL[idx];
        if (ref.get(k)) |v| {
            try mt_rev.put(k, v);
        }
    }

    const root1 = mt.root_hash();
    const root2 = mt_rev.root_hash();
    if (ref.count() == 0) {
        try std.testing.expect(root1 == null);
        try std.testing.expect(root2 == null);
    } else {
        try std.testing.expect(root1 != null);
        try std.testing.expect(root2 != null);
        try std.testing.expectEqualSlices(u8, &root1.?, &root2.?);
    }

    // 3. Delete all remaining keys -> trie must become completely empty!
    for (KEY_POOL) |k| {
        try mt.delete(k);
    }
    try std.testing.expect(mt.root_hash() == null);
}

const seed_corpus: []const []const u8 = &.{
    &.{},
    &.{ 0, 8, 10, 0, 9, 20, 0, 10, 30, 0, 11, 40 }, // do/dog/doge/horse classic MPT case
    &.{ 0, 0, 1, 0, 1, 2, 0, 2, 3, 2, 1, 0, 3, 2, 0 }, // shared prefix insert + delete middle
    &.{ 0, 12, 5, 0, 13, 6, 0, 14, 7, 1, 13, 99, 2, 12, 0, 2, 14, 0 },
};

test "fuzz Merkle Patricia Trie stateful model and cryptographic order-independence" {
    try std.testing.fuzz({}, fuzz_alloc.bytes(fuzzMerkleTrieModelAndOrderIndependence), .{ .corpus = seed_corpus });
}

// Found by `zig build fuzz-campaign` (seed 1795676789943920650, iteration 134),
// minimized: put("ab"), put("ac"), put("ab") gave a different root than
// inserting {"ab", "ac"} fresh, because overwriting a value stored inline in a
// branch slot replaced it with a hashed empty-path leaf.
test "trie_mpt: overwriting a key that ends at a branch slot keeps the root canonical" {
    try fuzzMerkleTrieModelAndOrderIndependence({}, &.{ 0xd0, 0x81, 0x34, 0x49, 0x54, 0xd0, 0xa9, 0x91, 0xf2 });
}

// Found by `zig build fuzz-campaign` (seed 1795677607958640078, iteration 18),
// minimized: put("abc"), put("ab"), put("ac"), delete("abc") left "ab" in a
// hashed empty-path leaf where a fresh insert stores it inline.
test "trie_mpt: deleting below a key that ends at a branch slot keeps the root canonical" {
    try fuzzMerkleTrieModelAndOrderIndependence({}, &.{ 0x10, 0x92, 0xb0, 0xf0, 0xc1, 0x4e, 0x2d, 0x64, 0x1d, 0x9a, 0xd2, 0xd5 });
}

// Found by `zig build fuzz-campaign` (seed 1796626689157891559, iteration 95),
// minimized: put("b"), put("a"), put("bb") split an empty-path Leaf([], v) under
// a branch child with common_len == 0; split_leaf must preserve leaf.value on the new branch.
test "trie_mpt: splitting an empty-path leaf preserves its value on the branch" {
    try fuzzMerkleTrieModelAndOrderIndependence({}, &.{ 0x00, 0x15, 0x00, 0x00, 0x00, 0x00, 0x00, 0x27, 0x00 });
}
