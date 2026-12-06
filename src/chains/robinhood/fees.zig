//! Nitro fee credits for sequenced user transactions with tips disabled.
//! Gas is measured after EVM refunds. Credits precede any multi-dimensional refund.
const std = @import("std");

pub const Credits = struct {
    poster: u256,
    infra: u256,
    network: u256,
};

/// L1 poster gas charged to a sequenced user transaction at its pre-state compression level.
pub fn signedPosterGas(
    allocator: std.mem.Allocator,
    envelope: []const u8,
    level: u32,
    unit_price: u256,
    paid_price: u256,
) !u64 {
    if (envelope.len == 0) return error.MissingSignedEnvelope;
    return gasForUnits(try posterUnits(allocator, envelope, level, false), unit_price, paid_price);
}

/// Estimation takes Nitro's synthesized message envelope and adds 16 bytes plus 1% padding.
pub fn posterUnits(allocator: std.mem.Allocator, envelope: []const u8, level: u32, estimate: bool) !u64 {
    if (envelope.len == 0) return error.MissingSignedEnvelope;
    const length = try @import("nitro_brotli").compressedSize(allocator, envelope, level);
    const units = @as(u64, length) *| 16;
    if (!estimate) return units;
    return @intCast(@min((@as(u128, units) + 256) * 10_100 / 10_000, std.math.maxInt(u64)));
}

/// Convert the Brotli length of the signed envelope to gas at the paid price (Nitro GetPosterGas).
pub fn posterGas(compressed: u64, unit_price: u256, paid_price: u256) u64 {
    return gasForUnits(compressed *| 16, unit_price, paid_price);
}

pub fn gasForUnits(units: u64, unit_price: u256, paid_price: u256) u64 {
    if (paid_price == 0) return 0;
    const cost = @as(u512, unit_price) * units;
    return @intCast(@min(cost / paid_price, std.math.maxInt(u64)));
}

/// Split charged gas before any multi-dimensional refund (Nitro EndTxHook).
pub fn credits(
    gas: u64,
    poster: u64,
    base: u256,
    minimum: u256,
    has_infra: bool,
) error{ InvalidPosterGas, FeeOverflow }!Credits {
    if (poster > gas) return error.InvalidPosterGas;
    const total = std.math.mul(u256, gas, base) catch return error.FeeOverflow;
    const l1 = @as(u256, poster) * base;
    const infra = if (has_infra) @as(u256, gas - poster) * @min(minimum, base) else 0;
    return .{ .poster = l1, .infra = infra, .network = total - l1 - infra };
}

test "Robinhood Chain nonzero poster charge matches the receipt from mainnet block 100000000" {
    const expect = std.testing.expectEqual;
    const poster = posterGas(184, 782_007, 20_074_000);
    try expect(@as(u64, 114), poster);
    const fees = try credits(37_149, poster, 20_074_000, 20_000_000, true);
    try expect(@as(u256, 2_288_436_000), fees.poster);
    try expect(@as(u256, 740_700_000_000), fees.infra);
    try expect(@as(u256, 2_740_590_000), fees.network);
}

test "Robinhood Chain fee credits handle zero infra account, high minimum, and invalid receipts" {
    const noinfra = try credits(3, 1, 7, 10, false);
    try std.testing.expectEqual(@as(u256, 0), noinfra.infra);
    try std.testing.expectEqual(@as(u256, 14), noinfra.network);
    const high = try credits(3, 1, 7, 10, true);
    try std.testing.expectEqual(@as(u256, 14), high.infra);
    try std.testing.expectEqual(@as(u256, 0), high.network);
    try std.testing.expectError(error.InvalidPosterGas, credits(1, 2, 1, 1, false));
    try std.testing.expectError(error.FeeOverflow, credits(2, 1, std.math.maxInt(u256), 1, true));
}

test "Robinhood Chain poster cost division preserves products above 256 bits" {
    const max = std.math.maxInt(u256);
    try std.testing.expectEqual(@as(u64, 16), posterGas(1, max, max));
    try std.testing.expectEqual(@as(u64, 0), posterGas(1, 1, 0));
    try std.testing.expectEqual(std.math.maxInt(u64), posterGas(std.math.maxInt(u64), max, 1));
}

test "Robinhood Chain signed EIP-1559 envelope has the canonical 114 poster gas" {
    const hex = "02f8b1821237831dd9c080840263f040830493e09413e8fcc02af6a33c7f05759c21a48cf79c296c3a80b844" ++
        "b66218420000000000000000000000000000000000000000000000000000001fbfadeaaa000000000000000000000000" ++
        "0000000000000000000000000000000000000000c001a07afd767be793d1c7ea938379d21aa34efbaa7119479b46b" ++
        "5c76de046befbb348a03e5f67c7f7e2d847e1777903e6fcf0e26b2d93be50e802de23d448b3592597fa";
    var bytes: [hex.len / 2]u8 = undefined;
    const envelope = try std.fmt.hexToBytes(&bytes, hex);
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 184), try @import("nitro_brotli").compressedSize(allocator, envelope, 1));
    try std.testing.expectEqual(@as(u64, 114), try signedPosterGas(allocator, envelope, 1, 782_007, 20_074_000));
    try std.testing.expectError(error.InvalidBrotliLevel, signedPosterGas(allocator, envelope, 12, 1, 1));
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, signedPosterGas(failing.allocator(), envelope, 1, 1, 1));
    try std.testing.expectError(error.MissingSignedEnvelope, signedPosterGas(allocator, &.{}, 1, 1, 1));
}
