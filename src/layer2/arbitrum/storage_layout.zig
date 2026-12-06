//! First 256 words of the ArbOS root, pricing, and feature namespaces.
const std = @import("std");

pub const Space = enum { root, l1_pricing, l2_pricing, features };
const Hash = std.crypto.hash.sha3.Keccak256;

/// Nitro Storage.mapAddress preserves the low byte of the key for page locality.
pub fn slot(comptime space: Space, offset: u8) u256 {
    const page = comptime blk: {
        @setEvalBranchQuota(200_000);
        var hash = Hash.init(.{});
        if (space != .root) {
            const id: u8 = switch (space) {
                .l1_pricing => 0,
                .l2_pricing => 1,
                .features => 9,
                .root => @compileError("root namespace has no subspace ID"),
            };
            var prefix: [32]u8 = undefined;
            Hash.hash(&.{id}, &prefix, .{});
            hash.update(&prefix);
        }
        hash.update(&@as([31]u8, @splat(0)));
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        digest[31] = 0;
        break :blk std.mem.readInt(u256, &digest, .big);
    };
    return page | offset;
}

/// Open the gas-pricing vector in L2PricingState, then map its length or an indexed constraint field.
pub fn constraintSlot(comptime multi: bool, index: ?u64, offset: u8) u256 {
    var prefix = comptime blk: {
        @setEvalBranchQuota(200_000);
        var parent: [32]u8 = undefined;
        Hash.hash(&.{1}, &parent, .{});
        var child: [32]u8 = undefined;
        Hash.hash(&(parent ++ [_]u8{@intFromBool(multi)}), &child, .{});
        break :blk child;
    };
    if (index) |n| {
        var id: [40]u8 = undefined;
        id[0..32].* = prefix;
        std.mem.writeInt(u64, id[32..40], n, .big);
        Hash.hash(&id, &prefix, .{});
    }
    var page: [32]u8 = undefined;
    Hash.hash(&(prefix ++ @as([31]u8, @splat(0))), &page, .{});
    page[31] = offset;
    return std.mem.readInt(u256, &page, .big);
}

test "Robinhood Chain single and multi-gas constraint vectors use the persisted Nitro keys" {
    const expect = std.testing.expectEqual;
    try expect(
        @as(u256, 0x52232757544c763eb1c1511dc67b97f352c88a089b72a204b89e1c66fc278300),
        constraintSlot(false, null, 0),
    );
    try expect(
        @as(u256, 0x8f7aed2cb8940fe010e349f7f79e53dbe1135ed2431e82b0c90a85943c425700),
        constraintSlot(true, null, 0),
    );
    try expect(
        @as(u256, 0xb030e80be1d37b800ea9902aab7481a1eea35835f84698282506b483b7472102),
        constraintSlot(false, 1, 2),
    );
}

test "Robinhood Chain ArbOS raw storage keys match the mainnet RPC" {
    const expect = std.testing.expectEqual;
    try expect(@as(u256, 0x15fed0451499512d95f3ec5a41c878b9de55f21878b5b4e190d4667ec709b406), slot(.root, 6));
    try expect(@as(u256, 0xa9f6f085d78d1d37c5819e5c16c9e03198bd14e08cd1f6f8191bc6207b9e9707), slot(.l1_pricing, 7));
    try expect(@as(u256, 0xe54de2a4cdacc0a0059d2b6e16348103df8c4aff409c31e40ec73d11926c8203), slot(.l2_pricing, 3));
    try expect(@as(u256, 0xefc8dd7022cc6868c21a903d9f02794bd02dbc621457d359f75e9f68bc7b1100), slot(.features, 0));
}
