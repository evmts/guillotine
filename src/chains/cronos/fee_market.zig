//! Ethermint fee-market arithmetic. Amounts are denominated in the smallest CRO unit.

const std = @import("std");
const Address = @import("voltaire").Address;

/// Cosmos SDK address.Hash("fee_collector"), the first 20 bytes of SHA-256.
pub const collector = Address.fromU256(0xf1829676db577682e944fc3493d451b67ff3e29f);

pub const decimal_scale = 1_000_000_000_000_000_000;

pub const Params = struct {
    no_base_fee: bool = false,
    base_fee_change_denominator: u32 = 300,
    elasticity_multiplier: u32 = 4,
    enable_height: u64 = 0,
    /// The persistent x/feemarket BaseFee parameter, updated at BeginBlock.
    base_fee: ?u256 = 375_000_000_000,
    /// Integer and fractional parts of the Cosmos LegacyDec parameter.
    min_gas_price: u256 = 375_000_000_000,
    min_gas_price_fraction: u64 = 0,
    min_gas_multiplier: u64 = decimal_scale / 2,

    pub fn validate(self: Params) error{InvalidFeeMarketParams}!void {
        if (self.base_fee_change_denominator == 0 or self.elasticity_multiplier == 0 or
            self.min_gas_multiplier > decimal_scale or self.min_gas_price_fraction >= decimal_scale)
            return error.InvalidFeeMarketParams;
    }

    pub fn acceptsPrice(self: Params, price: u256) bool {
        return price > self.min_gas_price or (price == self.min_gas_price and self.min_gas_price_fraction == 0);
    }

    /// Calculate the next fee from the persisted block gas wanted, using the current
    /// block's consensus MaxGas. The minimum price floor applies only on a decrease.
    pub fn calcBaseFee(self: Params, height: u64, max_gas: u64, parent_gas_wanted: u64) !?u256 {
        try self.validate();
        if (self.no_base_fee or height < self.enable_height) return null;
        if (height == self.enable_height) return self.base_fee;
        const fee = self.base_fee orelse return null;
        if (max_gas > std.math.maxInt(i64)) return error.InvalidBlockGasLimit;
        const target = max_gas / self.elasticity_multiplier;
        if (parent_gas_wanted == target) return fee;
        if (target == 0) return error.ZeroGasTarget;

        const increase = parent_gas_wanted > target;
        const gas_delta = if (increase) parent_gas_wanted - target else target - parent_gas_wanted;
        const delta = @as(u320, fee) * gas_delta / target / self.base_fee_change_denominator;
        if (increase) {
            return std.math.cast(u256, @as(u320, fee) + @max(delta, 1)) orelse error.BaseFeeOverflow;
        }
        return @max(fee - @as(u256, @intCast(delta)), self.min_gas_price);
    }

    /// Cosmos EndBlock persists max(gas used, gas wanted * min gas multiplier).
    pub fn blockGasWanted(self: Params, gas_wanted: u64, gas_used: u64) !u64 {
        try self.validate();
        if (gas_wanted > std.math.maxInt(i64) or gas_used > std.math.maxInt(i64)) return error.InvalidBlockGas;
        return @max(gas_used, @as(u64, @intCast(@as(u128, gas_wanted) * self.min_gas_multiplier / decimal_scale)));
    }
};

test "Cronos Ethermint base fee honors disabled, activation, target, rounding, and decrease floor" {
    var params: Params = .{ .base_fee = 1001, .min_gas_price = 999, .min_gas_price_fraction = 1, .enable_height = 10 };
    try std.testing.expectEqual(null, try params.calcBaseFee(9, 60_000_000, 0));
    try std.testing.expectEqual(@as(?u256, 1001), try params.calcBaseFee(10, 60_000_000, 0));
    try std.testing.expectEqual(@as(?u256, 1001), try params.calcBaseFee(11, 60_000_000, 15_000_000));
    try std.testing.expectEqual(@as(?u256, 1002), try params.calcBaseFee(11, 60_000_000, 15_000_001));
    try std.testing.expectEqual(@as(?u256, 1011), try params.calcBaseFee(11, 60_000_000, 60_000_000));
    try std.testing.expectEqual(@as(?u256, 999), try params.calcBaseFee(11, 60_000_000, 0));
    try std.testing.expect(!params.acceptsPrice(999));
    try std.testing.expect(params.acceptsPrice(1000));
    params.no_base_fee = true;
    try std.testing.expectEqual(null, try params.calcBaseFee(11, 60_000_000, 0));
}

test "Cronos block gas wanted uses a truncating decimal multiplier" {
    const params: Params = .{};
    try std.testing.expectEqual(@as(u64, 25_000), try params.blockGasWanted(50_001, 21_000));
    try std.testing.expectEqual(@as(u64, 25_001), try params.blockGasWanted(50_001, 25_001));
}
