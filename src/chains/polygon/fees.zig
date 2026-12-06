//! Polygon PoS (Bor) fee settlement and BurntContract accounting.
//!
//! Mirrors `0xPolygon/bor` `core/state_transition.go`:
//! - Upfront deduction: `gas_limit * effective_gas_price`
//! - Priority fee `(effective_gas_price - base_fee) * gas_used` -> `coinbase`
//! - Base fee `base_fee * gas_used` -> `BurntContract(chain, block_number)` (NOT burned!)
//! - Unused gas `(gas_limit - gas_used) * effective_gas_price` -> refunded to sender
//!
//! Exact wei conservation holds identically:
//! `burnt_contract_credit + coinbase_credit + sender_refund == upfront_gas_cost`.

const std = @import("std");
const invariant = @import("../../internal/invariant.zig");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");
const system_contracts = @import("system_contracts.zig");

pub const Address = primitives.Address;
pub const PolygonChain = hardforks.PolygonChain;

pub const FeeError = error{
    GasUsedExceedsLimit,
    GasPriceBelowBaseFee,
    FeeOverflow,
};

/// Exact wei distribution for one Polygon PoS user transaction.
pub const Settlement = struct {
    upfront_gas_cost: u256,
    burnt_contract: ?Address,
    burnt_contract_credit: u256,
    coinbase_credit: u256,
    sender_refund: u256,
};

/// Compute Bor EIP-1559 fee settlement for `chain` at `block_number`.
pub fn settle(
    chain: PolygonChain,
    block_number: u64,
    gas_limit: u64,
    gas_used: u64,
    base_fee: u256,
    effective_gas_price: u256,
) FeeError!Settlement {
    if (gas_used > gas_limit) return error.GasUsedExceedsLimit;
    if (effective_gas_price < base_fee) return error.GasPriceBelowBaseFee;

    const upfront = std.math.mul(u256, @as(u256, gas_limit), effective_gas_price) catch {
        return error.FeeOverflow;
    };
    const burnt_addr = system_contracts.burntContractAt(chain, block_number);
    const base_paid = std.math.mul(u256, @as(u256, gas_used), base_fee) catch {
        return error.FeeOverflow;
    };
    const tip_rate = effective_gas_price - base_fee;
    const tip_paid = std.math.mul(u256, @as(u256, gas_used), tip_rate) catch {
        return error.FeeOverflow;
    };
    const unused = gas_limit - gas_used;
    const refund = std.math.mul(u256, @as(u256, unused), effective_gas_price) catch {
        return error.FeeOverflow;
    };

    const burnt_credit: u256 = if (burnt_addr != null) base_paid else 0;
    const coinbase_credit: u256 = if (burnt_addr != null) tip_paid else base_paid + tip_paid;
    invariant.assert(
        burnt_credit +| coinbase_credit +| refund == upfront,
        "polygon.fees.settle: wei conservation violated",
    );
    return .{
        .upfront_gas_cost = upfront,
        .burnt_contract = burnt_addr,
        .burnt_contract_credit = burnt_credit,
        .coinbase_credit = coinbase_credit,
        .sender_refund = refund,
    };
}

const testing = std.testing;

test "Polygon fee settlement routes base fee to BurntContract with exact wei conservation" {
    const london_s = try settle(.mainnet, hardforks.MAINNET.london, 100_000, 21_000, 30_000_000_000, 35_000_000_000);
    try testing.expect(london_s.burnt_contract.?.equals(system_contracts.MAINNET_BURNT_LONDON));
    try testing.expectEqual(@as(u256, 21_000 * 30_000_000_000), london_s.burnt_contract_credit);
    try testing.expectEqual(@as(u256, 21_000 * 5_000_000_000), london_s.coinbase_credit);
    try testing.expectEqual(@as(u256, 79_000 * 35_000_000_000), london_s.sender_refund);
    try testing.expectEqual(
        london_s.upfront_gas_cost,
        london_s.burnt_contract_credit + london_s.coinbase_credit + london_s.sender_refund,
    );

    const lisovo_s = try settle(.mainnet, hardforks.MAINNET.lisovo, 50_000, 50_000, 25_000_000_000, 25_000_000_000);
    try testing.expect(lisovo_s.burnt_contract.?.equals(system_contracts.MAINNET_BURNT_LISOVO));
    try testing.expectEqual(@as(u256, 0), lisovo_s.coinbase_credit);
    try testing.expectEqual(@as(u256, 0), lisovo_s.sender_refund);
    try testing.expectEqual(lisovo_s.upfront_gas_cost, lisovo_s.burnt_contract_credit);

    // Pre-London sends full fee to coinbase and has no BurntContract.
    const pre = try settle(.mainnet, hardforks.MAINNET.london - 1, 21_000, 21_000, 0, 20_000_000_000);
    try testing.expect(pre.burnt_contract == null);
    try testing.expectEqual(@as(u256, 0), pre.burnt_contract_credit);
    try testing.expectEqual(pre.upfront_gas_cost, pre.coinbase_credit);
}
