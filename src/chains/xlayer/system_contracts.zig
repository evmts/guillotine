//! Canonical X Layer predeploys, fee vaults, and OKB gas-token contracts.
//!
//! Source: `okx/optimism` `packages/contracts-bedrock/src/libraries/Predeploys.sol`
//! (commit `68c911fb`, the `deps/optimism` pin of `okx/xlayer-reth`) and the shared
//! OP Stack constants in `src/layer2/optimism/constants.zig`.
//!
//! OKB is the native gas asset. X Layer runs the OP Stack custom gas token design in
//! which `L1Block.isCustomGasToken()` is true and native OKB enters and leaves through
//! `LiquidityController` / `NativeAssetLiquidity`; the legacy `L1Block.gasPayingToken()`
//! getter reverts with `L1BlockCGT: deprecated` on Mainnet.

const std = @import("std");
const primitives = @import("voltaire");
const op_constants = @import("../../layer2/optimism/constants.zig");

pub const Address = primitives.Address;

/// Symbol and name returned by `L1Block.gasPayingTokenSymbol()` / `gasPayingTokenName()`.
pub const NATIVE_SYMBOL = "OKB";
pub const NATIVE_NAME = "OKB";
/// Decimals of native OKB.
pub const NATIVE_DECIMALS: u8 = 18;
/// One OKB in wei.
pub const OKB: u256 = 1_000_000_000_000_000_000;

/// Wrapped native asset predeploy (`WETH` slot of the OP Stack; wraps OKB here).
pub const WRAPPED_NATIVE: Address = Address.fromU256(0x4200000000000000000000000000000000000006);
pub const L2_CROSS_DOMAIN_MESSENGER: Address = op_constants.L2_CROSS_DOMAIN_MESSENGER_ADDRESS;
pub const GAS_PRICE_ORACLE: Address = op_constants.GAS_PRICE_ORACLE_ADDRESS;
pub const L2_STANDARD_BRIDGE: Address = Address.fromU256(0x4200000000000000000000000000000000000010);
/// Block coinbase of every X Layer block; receives priority fees.
pub const SEQUENCER_FEE_VAULT: Address = op_constants.SEQUENCER_FEE_VAULT_ADDRESS;
/// L1 attributes predeploy read by the L1 data fee and operator fee formulas.
pub const L1_BLOCK: Address = op_constants.L1_BLOCK_ADDRESS;
pub const L2_TO_L1_MESSAGE_PASSER: Address = Address.fromU256(0x4200000000000000000000000000000000000016);
pub const PROXY_ADMIN: Address = Address.fromU256(0x4200000000000000000000000000000000000018);
/// Receives `gas_used * base_fee`.
pub const BASE_FEE_VAULT: Address = op_constants.BASE_FEE_VAULT_ADDRESS;
/// Receives the L1 data fee.
pub const L1_FEE_VAULT: Address = op_constants.L1_FEE_VAULT_ADDRESS;
/// Receives the Isthmus+ operator fee.
pub const OPERATOR_FEE_VAULT: Address = op_constants.OPERATOR_FEE_VAULT_ADDRESS;
/// Holds the native OKB liquidity released to and absorbed from bridged supply.
pub const NATIVE_ASSET_LIQUIDITY: Address = Address.fromU256(0x4200000000000000000000000000000000000029);
/// Authorized minter/burner of native OKB against `NATIVE_ASSET_LIQUIDITY`.
pub const LIQUIDITY_CONTROLLER: Address = Address.fromU256(0x420000000000000000000000000000000000002a);

/// Sender of the L1 attributes deposit that opens every block.
pub const L1_ATTRIBUTES_DEPOSITOR: Address = Address{
    .bytes = .{
        0xde, 0xad, 0xde, 0xad, 0xde, 0xad, 0xde, 0xad, 0xde, 0xad,
        0xde, 0xad, 0xde, 0xad, 0xde, 0xad, 0xde, 0xad, 0x00, 0x01,
    },
};

/// The four vaults a user transaction's fee is split across.
pub const FEE_VAULTS = [_]Address{
    SEQUENCER_FEE_VAULT,
    BASE_FEE_VAULT,
    L1_FEE_VAULT,
    OPERATOR_FEE_VAULT,
};

/// Size of the OP Stack predeploy namespace `0x4200...0000`..`0x4200...07ff`.
pub const PREDEPLOY_NAMESPACE_SIZE: u256 = 2_048;
const PREDEPLOY_NAMESPACE_BASE: u256 = 0x4200000000000000000000000000000000000000;

/// True for an address inside the OP Stack predeploy namespace.
pub fn isPredeploy(address: Address) bool {
    const value = address.toU256();
    return value >= PREDEPLOY_NAMESPACE_BASE and value - PREDEPLOY_NAMESPACE_BASE < PREDEPLOY_NAMESPACE_SIZE;
}

/// True for one of the four fee vaults.
pub fn isFeeVault(address: Address) bool {
    for (FEE_VAULTS) |vault| {
        if (vault.equals(address)) return true;
    }
    return false;
}

const testing = std.testing;

test "X Layer predeploy addresses match okx/optimism Predeploys.sol" {
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000006), WRAPPED_NATIVE.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000007), L2_CROSS_DOMAIN_MESSENGER.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000000F), GAS_PRICE_ORACLE.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000010), L2_STANDARD_BRIDGE.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000011), SEQUENCER_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000015), L1_BLOCK.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000016), L2_TO_L1_MESSAGE_PASSER.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000018), PROXY_ADMIN.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000019), BASE_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001A), L1_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001B), OPERATOR_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000029), NATIVE_ASSET_LIQUIDITY.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000002A), LIQUIDITY_CONTROLLER.toU256());
    try testing.expectEqual(
        @as(u256, 0xDeaDDEaDDeAdDeAdDEAdDEaddeAddEAdDEAd0001),
        L1_ATTRIBUTES_DEPOSITOR.toU256(),
    );
}

test "X Layer predeploy namespace and fee vault classification" {
    try testing.expect(isPredeploy(L1_BLOCK));
    try testing.expect(isPredeploy(LIQUIDITY_CONTROLLER));
    try testing.expect(isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE_BASE)));
    try testing.expect(isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE_BASE + 0x7ff)));
    try testing.expect(!isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE_BASE + 0x800)));
    try testing.expect(!isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE_BASE - 1)));
    try testing.expect(!isPredeploy(L1_ATTRIBUTES_DEPOSITOR));

    for (FEE_VAULTS) |vault| {
        try testing.expect(isFeeVault(vault));
        try testing.expect(isPredeploy(vault));
    }
    try testing.expect(!isFeeVault(L1_BLOCK));
    try testing.expect(!isFeeVault(NATIVE_ASSET_LIQUIDITY));
    try testing.expectEqual(@as(u256, 1_000_000_000_000_000_000), OKB);
    try testing.expectEqual(@as(u8, 18), NATIVE_DECIMALS);
    try testing.expectEqualStrings("OKB", NATIVE_SYMBOL);
}
