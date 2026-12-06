//! Mantle op-geth protocol_params.go and rollup_cost.go.
const std = @import("std");
const op = @import("../../layer2/optimism/constants.zig");

pub const BASE = op.BASE_FEE_VAULT_ADDRESS;
pub const L1 = op.L1_FEE_VAULT_ADDRESS;
pub const SEQUENCER = op.SEQUENCER_FEE_VAULT_ADDRESS;
pub const OPERATOR = op.OPERATOR_FEE_VAULT_ADDRESS;
pub const L1_BLOCK = op.L1_BLOCK_ADDRESS;
pub const ORACLE = op.GAS_PRICE_ORACLE_ADDRESS;
pub const TOKEN_RATIO_SLOT = 0;
pub const DECIMALS = 18;
pub const BVM_ETH = @import("voltaire").Address.fromU256(0xdeaddeaddeaddeaddeaddeaddeaddeaddead1111);

test "Mantle MNT oracle and BVM ETH addresses" {
    try std.testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000000f), ORACLE.toU256());
    try std.testing.expectEqual(@as(u16, 0x1111), @as(u16, @truncate(BVM_ETH.toU256())));
}

pub fn upgradeOwner(network: @import("hardforks.zig").Network, db: anytype, time: u64) !void {
    if (network == .mainnet and time == network.schedule().everest) {
        const admin = @import("voltaire").Address.fromU256(0x4200000000000000000000000000000000000018);
        try db.set_storage(admin.bytes, 0, 0x09734bb3980906bb217305ea6bd34256feeab105);
    }
}
