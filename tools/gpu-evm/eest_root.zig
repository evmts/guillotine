//! State root and logs hash of the Yellow Paper, for comparison with the hashes in the fixtures.
const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Keccak256 = std.crypto.hash.sha3.Keccak256;
const Buffer = std.ArrayList(u8);

/// keccak256.
pub fn keccak(bytes: []const u8) types.Hash {
    var out: types.Hash = undefined;
    Keccak256.hash(bytes, &out, .{});
    return out;
}

fn header(arena: Allocator, out: *Buffer, base: u8, len: usize) !void {
    if (len < 56) return out.append(arena, base + @as(u8, @intCast(len)));
    var word: [8]u8 = undefined;
    std.mem.writeInt(u64, &word, len, .big);
    const size = std.mem.trimStart(u8, &word, &.{0});
    try out.append(arena, base + 55 + @as(u8, @intCast(size.len)));
    try out.appendSlice(arena, size);
}

fn string(arena: Allocator, out: *Buffer, bytes: []const u8) !void {
    if (bytes.len == 1 and bytes[0] < 0x80) return out.append(arena, bytes[0]);
    try header(arena, out, 0x80, bytes.len);
    try out.appendSlice(arena, bytes);
}

fn number(arena: Allocator, out: *Buffer, value: u256) !void {
    var word: [32]u8 = undefined;
    std.mem.writeInt(u256, &word, value, .big);
    try string(arena, out, std.mem.trimStart(u8, &word, &.{0}));
}

fn list(arena: Allocator, out: *Buffer, payload: []const u8) !void {
    try header(arena, out, 0xc0, payload.len);
    try out.appendSlice(arena, payload);
}

/// A trie leaf. The key is a hash, so all paths have 64 nibbles.
const Leaf = struct {
    key: types.Hash,
    value: []const u8,

    fn before(_: void, a: Leaf, b: Leaf) bool {
        return std.mem.order(u8, &a.key, &b.key) == .lt;
    }

    fn nibble(self: *const Leaf, i: usize) u8 {
        const byte = self.key[i / 2];
        return if (i % 2 == 0) byte >> 4 else byte & 15;
    }
};

/// Hex-prefix encoding of nibbles [from, end) as an RLP string.
fn path(arena: Allocator, out: *Buffer, leaf: *const Leaf, from: usize, end: usize, last: bool) !void {
    var bytes: [33]u8 = undefined;
    const flag: u8 = if (last) 0x20 else 0;
    var at = from;
    if ((end - from) % 2 == 1) {
        bytes[0] = flag | 0x10 | leaf.nibble(at);
        at += 1;
    } else bytes[0] = flag;
    var n: usize = 1;
    while (at < end) : (at += 2) {
        bytes[n] = leaf.nibble(at) << 4 | leaf.nibble(at + 1);
        n += 1;
    }
    try string(arena, out, bytes[0..n]);
}

/// RLP of the node above `leaves`, which are sorted, different and equal in the first `depth` nibbles.
fn node(arena: Allocator, leaves: []const Leaf, depth: usize) Allocator.Error![]const u8 {
    var payload: Buffer = .empty;
    if (leaves.len == 1) {
        try path(arena, &payload, &leaves[0], depth, 64, true);
        try string(arena, &payload, leaves[0].value);
    } else {
        var fork = depth;
        const last = &leaves[leaves.len - 1];
        while (leaves[0].nibble(fork) == last.nibble(fork)) fork += 1;
        if (fork > depth) {
            try path(arena, &payload, &leaves[0], depth, fork, false);
            try child(arena, &payload, leaves, fork);
        } else {
            var from: usize = 0;
            for (0..16) |n| {
                var end = from;
                while (end < leaves.len and leaves[end].nibble(depth) == n) end += 1;
                if (end == from) try payload.append(arena, 0x80) else {
                    try child(arena, &payload, leaves[from..end], depth + 1);
                }
                from = end;
            }
            try payload.append(arena, 0x80);
        }
    }
    var out: Buffer = .empty;
    try list(arena, &out, payload.items);
    return out.items;
}

/// Appends a node below 32 bytes as it is and any other by its hash.
fn child(arena: Allocator, out: *Buffer, leaves: []const Leaf, depth: usize) Allocator.Error!void {
    const bytes = try node(arena, leaves, depth);
    if (bytes.len < 32) return out.appendSlice(arena, bytes);
    try string(arena, out, &keccak(bytes));
}

fn root(arena: Allocator, leaves: []Leaf) !types.Hash {
    if (leaves.len == 0) return keccak(&.{0x80});
    std.mem.sort(Leaf, leaves, {}, Leaf.before);
    return keccak(try node(arena, leaves, 0));
}

/// Root of a state without missing accounts and zero slots, as `diff.normalize` returns it.
pub fn state(arena: Allocator, accounts: []const types.Account) !types.Hash {
    const leaves = try arena.alloc(Leaf, accounts.len);
    for (accounts, leaves) |*account, *leaf| {
        const slots = try arena.alloc(Leaf, account.storage.len);
        for (account.storage, slots) |slot, *item| {
            var key: [32]u8 = undefined;
            std.mem.writeInt(u256, &key, slot.key, .big);
            var value: Buffer = .empty;
            try number(arena, &value, slot.value);
            item.* = .{ .key = keccak(&key), .value = value.items };
        }
        var fields: Buffer = .empty;
        try number(arena, &fields, account.nonce);
        try number(arena, &fields, account.balance);
        try string(arena, &fields, &try root(arena, slots));
        try string(arena, &fields, &keccak(account.code));
        var value: Buffer = .empty;
        try list(arena, &value, fields.items);
        leaf.* = .{ .key = keccak(&account.address), .value = value.items };
    }
    return root(arena, leaves);
}

/// keccak256 of the RLP list of logs.
pub fn logs(arena: Allocator, items: []const types.Log) !types.Hash {
    var all: Buffer = .empty;
    for (items) |*log| {
        var topics: Buffer = .empty;
        for (log.topics) |topic| {
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, topic, .big);
            try string(arena, &topics, &word);
        }
        var fields: Buffer = .empty;
        try string(arena, &fields, &log.address);
        try list(arena, &fields, topics.items);
        try string(arena, &fields, log.data);
        try list(arena, &all, fields.items);
    }
    var out: Buffer = .empty;
    try list(arena, &out, all.items);
    return keccak(out.items);
}

fn expectHash(comptime hex: []const u8, hash: types.Hash) !void {
    var want: types.Hash = undefined;
    _ = try std.fmt.hexToBytes(&want, hex);
    try std.testing.expectEqualSlices(u8, &want, &hash);
}

test "roots of published examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectHash("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421", try state(arena, &.{}));
    try expectHash("1dcc4de8dec75d7aab85b567b6ccd41ad312451b948a7413f0a142fd40d49347", try logs(arena, &.{}));
    // post.hash of for_osaka/frontier/validation/transaction/sender_balance_insufficient_state_test.json.
    var address: types.Address = undefined;
    _ = try std.fmt.hexToBytes(&address, "43e6f595ac8e8c6e584c7a2d9949a6bfae8c4287");
    const account: types.Account = .{ .address = address, .nonce = 1, .code = &.{ 0x60, 1, 0x60, 0, 0x55, 0 } };
    try expectHash("7d2b9aab793f618eeb1773120fd525386b788a3947bd47ec6a7cfea9e51d1b6d", try state(arena, &.{account}));
}
