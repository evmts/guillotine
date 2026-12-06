//! Coreth params/hooks_libevm.go. Stateful calls require chain state from the embedding node.
const std = @import("std");
const native = @import("precompiles");
const spec = @import("../chain_spec.zig");
const Fork = @import("hardforks.zig").Fork;
const Address = spec.Address;
pub const WARP = @import("../avalanche/precompiles.zig").WARP;
pub const GATEWAY = Address.fromU256(0x0300000000000000000000000000000000000000);
pub const GENESIS = @import("system_contracts.zig").COINBASE;
pub const BALANCE = Address.fromU256(0x0100000000000000000000000000000000000001);
pub const CALL = Address.fromU256(0x0100000000000000000000000000000000000002);

fn p256(allocator: std.mem.Allocator, input: []const u8, gas: u64) native.PrecompileError!native.PrecompileResult {
    return native.p256verify.execute(allocator, input, gas, 6900);
}
pub fn entries(comptime fork: Fork) []const spec.PrecompileEntry {
    if (!fork.active(.Granite)) return &.{};
    return &.{.{ .address = native.p256verify.P256VERIFY_ADDRESS, .execute = p256 }};
}
pub fn deprecated(fork: Fork, address: Address) bool {
    if (address.eql(GENESIS)) return true;
    return (address.eql(BALANCE) or address.eql(CALL)) and (fork == .ApricotPhasePre6 or fork.active(.Banff));
}
test "Flare Granite enables EIP-7951 at 6900 gas" {
    try std.testing.expectEqual(0, entries(.Fortuna).len);
    try std.testing.expectEqual(1, entries(.Granite).len);
    try std.testing.expectError(error.OutOfGas, p256(std.testing.allocator, "", 6899));
    try std.testing.expect(deprecated(.Banff, CALL));
    try std.testing.expect(!deprecated(.ApricotPhase6, CALL));
}

// CB58-decoded and checksum-verified against go-flare genesis/genesis_test.go.
pub const BLOCKCHAIN_ID = word(0x77d3074dc510f43b09ac5be77edee276ef3b55f0097d504846aa8eec613fc625);
pub const NATIVE_ID = word(0xb3462fc39568bf99fd346d3cdcfe1fb900f14cdcf276e3c0d95f814af8537824);
fn word(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}
pub const height_selector = @import("system_contracts.zig").selector("getPChainHeight()");
pub const asset_selector = @import("system_contracts.zig").selector("getNativeAssetId()");
