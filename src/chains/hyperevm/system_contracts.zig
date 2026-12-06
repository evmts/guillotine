//! Canonical HyperEVM system addresses and the HYPE bridge system contract.
//!
//! Sources: Hyperliquid docs, "HyperCore <> HyperEVM transfers" (system addresses, `Received`
//! event), `eth_getCode(0x2222...2222)` on `rpc.hyperliquid.xyz/evm`, and nanoreth's README
//! (system transaction senders).

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// `COINBASE` of every HyperEVM block; receives burned priority fees.
pub const COINBASE: Address = primitives.ZERO_ADDRESS;

/// HYPE system address: HyperCore -> HyperEVM HYPE credits come from it, and sending HYPE to it
/// moves HYPE back to HyperCore.
pub const HYPE_SYSTEM_ADDRESS: Address = Address{ .bytes = @splat(0x22) };

/// CoreWriter system contract (`sendRawAction(bytes)`).
pub const CORE_WRITER_ADDRESS: Address = Address{ .bytes = @splat(0x33) };

/// Deployed runtime bytecode of `0x2222...2222` (solc 0.8.9): a payable `receive()` that emits
/// `Received(address indexed user, uint256 amount)` and rejects any calldata.
pub const HYPE_SYSTEM_CODE = hexBytes(
    "608060405236603f5760405134815233907f88a5966d370b9919b20f3e2c13ff65706f196a4e32cc2c12bf57088f" ++
        "885258749060200160405180910390a2005b600080fdfea2646970667358221220ca425db50898ac19f9e4676e86" ++
        "e8ebed9853baa048942f6306fe8a86b8d4abb964736f6c63430008090033",
);

/// `keccak256("Received(address,uint256)")`.
pub const RECEIVED_TOPIC: u256 = 0x88a5966d370b9919b20f3e2c13ff65706f196a4e32cc2c12bf57088f88525874;

/// Decode a hex literal into a comptime byte array.
pub fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(200_000);
    var out: [hex.len / 2]u8 = undefined;
    for (&out, 0..) |*byte, i| {
        byte.* = (hexNibble(hex[2 * i]) << 4) | hexNibble(hex[2 * i + 1]);
    }
    return out;
}

fn hexNibble(comptime char: u8) u8 {
    return switch (char) {
        '0'...'9' => char - '0',
        'a'...'f' => char - 'a' + 10,
        'A'...'F' => char - 'A' + 10,
        else => @compileError("invalid hex digit in system contract literal"),
    };
}

/// System address of a HyperCore spot token: first byte `0x20`, token index big-endian in the
/// low bytes. HYPE is the exception and uses `HYPE_SYSTEM_ADDRESS`.
pub fn tokenSystemAddress(token_index: u64) Address {
    var bytes: [20]u8 = @splat(0);
    bytes[0] = 0x20;
    std.mem.writeInt(u64, bytes[12..20], token_index, .big);
    return .{ .bytes = bytes };
}

/// True for an address HyperCore uses as the sender of zero-gas-price system transactions.
pub fn isSystemSender(address: Address) bool {
    if (address.equals(HYPE_SYSTEM_ADDRESS)) return true;
    if (address.bytes[0] != 0x20) return false;
    return std.mem.allEqual(u8, address.bytes[1..12], 0);
}

const testing = std.testing;

test "HyperEvm system addresses match the documented constants" {
    var expected: [20]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "2222222222222222222222222222222222222222");
    try testing.expectEqualSlices(u8, &expected, &HYPE_SYSTEM_ADDRESS.bytes);
    _ = try std.fmt.hexToBytes(&expected, "3333333333333333333333333333333333333333");
    try testing.expectEqualSlices(u8, &expected, &CORE_WRITER_ADDRESS.bytes);
    try testing.expect(COINBASE.equals(primitives.ZERO_ADDRESS));

    // Docs example: token index 200 -> 0x20000000000000000000000000000000000000c8.
    _ = try std.fmt.hexToBytes(&expected, "20000000000000000000000000000000000000c8");
    try testing.expectEqualSlices(u8, &expected, &tokenSystemAddress(200).bytes);
    try testing.expect(isSystemSender(tokenSystemAddress(200)));
    try testing.expect(isSystemSender(HYPE_SYSTEM_ADDRESS));
    try testing.expect(!isSystemSender(CORE_WRITER_ADDRESS));
    try testing.expect(!isSystemSender(primitives.ZERO_ADDRESS));
}

test "HyperEvm HYPE system contract bytecode embeds the Received topic" {
    try testing.expectEqual(@as(usize, 122), HYPE_SYSTEM_CODE.len);
    try testing.expectEqual(@as(u8, 0x60), HYPE_SYSTEM_CODE[0]);
    var topic: [32]u8 = undefined;
    std.mem.writeInt(u256, &topic, RECEIVED_TOPIC, .big);
    try testing.expect(std.mem.indexOf(u8, &HYPE_SYSTEM_CODE, &topic) != null);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash("Received(address,uint256)", &digest, .{});
    try testing.expectEqualSlices(u8, &digest, &topic);
}
