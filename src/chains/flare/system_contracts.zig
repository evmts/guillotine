//! go-flare core/daemon.go and flare-periphery-contracts 0.1.55 (flare/ContractRegistry.sol).
const std = @import("std");
const Address = @import("voltaire").Address;
const Keccak = std.crypto.hash.sha3.Keccak256;
pub const REGISTRY = Address.fromU256(0xaD67FE66660Fb8dFE9d6b1b4240d8650e30F6019);
pub const STATE_CONNECTOR = Address.fromU256(0x1000000000000000000000000000000000000001);
pub const DAEMON = Address.fromU256(0x1000000000000000000000000000000000000002);
pub const PRICE_SUBMITTER = Address.fromU256(0x1000000000000000000000000000000000000003);
pub const SUBMISSION = Address.fromU256(0x2cA6571Daa15ce734Bbd0Bf27D5C9D16787fc33f);
pub const COINBASE = Address.fromU256(0x0100000000000000000000000000000000000000);
pub const BURN = Address.fromU256(0xdead);

pub const Contract = enum {
    WNat,
    FtsoV2,
    FastUpdater,
    Relay,
    FdcVerification,
    FdcHub,
    AssetManagerController,
    AssetManagerFXRP,
};

pub fn selector(comptime signature: []const u8) [4]u8 {
    @setEvalBranchQuota(100000);
    var hash: [32]u8 = undefined;
    Keccak.hash(signature, &hash, .{});
    return hash[0..4].*;
}

/// Registry hashes Solidity abi.encode(string), including the offset, size and padding.
pub fn lookup(contract: Contract) [36]u8 {
    const name = @tagName(contract);
    var encoded: [96]u8 = @splat(0);
    encoded[31] = 32;
    encoded[63] = @intCast(name.len);
    @memcpy(encoded[64..][0..name.len], name);
    var data: [36]u8 = undefined;
    data[0..4].* = comptime selector("getContractAddressByHash(bytes32)");
    Keccak.hash(&encoded, data[4..36], .{});
    return data;
}

pub fn decodeAddress(word: []const u8) !Address {
    if (word.len != 32 or !std.mem.allEqual(u8, word[0..12], 0)) return error.InvalidAddressWord;
    if (std.mem.allEqual(u8, word, 0)) return error.UnregisteredContract;
    return .{ .bytes = word[12..32].* };
}

pub fn feed(id: [21]u8) [36]u8 {
    var data: [36]u8 = @splat(0);
    data[0..4].* = comptime selector("getFeedById(bytes21)");
    data[4..25].* = id;
    return data;
}

pub const Price = struct { value: u256, decimals: i8, timestamp: u64 };
pub fn decodeFeed(output: []const u8) !Price {
    if (output.len != 96) return error.InvalidFeed;
    const decimals = std.mem.readInt(i256, output[32..64], .big);
    return .{
        .value = std.mem.readInt(u256, output[0..32], .big),
        .decimals = std.math.cast(i8, decimals) orelse return error.InvalidFeed,
        .timestamp = std.math.cast(u64, std.mem.readInt(u256, output[64..96], .big)) orelse return error.InvalidFeed,
    };
}

pub fn relayRoot(protocol: u8, round: u32) [68]u8 {
    var data: [68]u8 = @splat(0);
    data[0..4].* = comptime selector("merkleRoots(uint256,uint256)");
    data[35] = protocol;
    std.mem.writeInt(u32, data[64..68], round, .big);
    return data;
}

/// Supply the trusted Relay root for this round and the ABI-encoded attestation response.
pub fn verifyProof(root: [32]u8, response: []const u8, siblings: []const [32]u8) bool {
    var hash: [32]u8 = undefined;
    Keccak.hash(response, &hash, .{});
    for (siblings) |node| {
        const pair = if (std.mem.lessThan(u8, &hash, &node)) hash ++ node else node ++ hash;
        Keccak.hash(&pair, &hash, .{});
    }
    return std.mem.eql(u8, &hash, &root);
}

pub fn attestation(time: u64, to: Address, input: []const u8, output: []const u8) ?[32]u8 {
    if (time < 1654041600 or time >= @import("hardforks.zig").Network.mainnet.activation(.Durango)) return null;
    if (!to.eql(STATE_CONNECTOR) or input.len < 36 or output.len != 32) return null;
    if (std.mem.readInt(u32, input[0..4], .big) != 0xcfd1fdad or
        std.mem.readInt(u64, output[24..32], .big) == 0) return null;
    return input[4..36].*;
}

test "Flare registry, feed ABI and sorted FDC proof reject corrupt data" {
    try std.testing.expect(!std.mem.eql(u8, &lookup(.WNat), &lookup(.FtsoV2)));
    try std.testing.expectError(error.UnregisteredContract, decodeAddress(&@as([32]u8, @splat(0))));
    var out: [96]u8 = @splat(0);
    @memset(out[32..64], 255);
    try std.testing.expectEqual(-1, (try decodeFeed(&out)).decimals);
    out[32] = 0;
    try std.testing.expectError(error.InvalidFeed, decodeFeed(&out));
    const sibling: [32]u8 = @splat(0);
    var leaf: [32]u8 = undefined;
    Keccak.hash("proof", &leaf, .{});
    var root: [32]u8 = undefined;
    Keccak.hash(&(sibling ++ leaf), &root, .{});
    try std.testing.expect(verifyProof(root, "proof", &.{sibling}));
    try std.testing.expect(!verifyProof(root, "changed", &.{sibling}));
}
