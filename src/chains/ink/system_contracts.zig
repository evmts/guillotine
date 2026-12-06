//! Ink predeploy, fee-vault and L1 system addresses.
//!
//! L2 predeploys are the OP Stack set shared with every Superchain chain
//! (`src/layer2/optimism/constants.zig`). L1 addresses come from
//! `ethereum-optimism/superchain-registry` at commit `864c1508a49c`,
//! `superchain/configs/{mainnet,sepolia}/ink.toml`.

const std = @import("std");
const primitives = @import("voltaire");
const op_constants = @import("../../layer2/optimism/constants.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const InkChain = hardforks.InkChain;

/// Block coinbase of every Ink block; receives priority fees.
pub const SEQUENCER_FEE_VAULT: Address = op_constants.SEQUENCER_FEE_VAULT_ADDRESS;
/// Receives `gas_used * base_fee`. Ink does not burn the base fee.
pub const BASE_FEE_VAULT: Address = op_constants.BASE_FEE_VAULT_ADDRESS;
/// Receives the L1 data-availability fee.
pub const L1_FEE_VAULT: Address = op_constants.L1_FEE_VAULT_ADDRESS;
/// Receives the operator fee (Isthmus onward).
pub const OPERATOR_FEE_VAULT: Address = op_constants.OPERATOR_FEE_VAULT_ADDRESS;
/// Stores the L1 attributes the fee formulas read.
pub const L1_BLOCK: Address = op_constants.L1_BLOCK_ADDRESS;
pub const GAS_PRICE_ORACLE: Address = op_constants.GAS_PRICE_ORACLE_ADDRESS;
pub const L2_CROSS_DOMAIN_MESSENGER: Address = op_constants.L2_CROSS_DOMAIN_MESSENGER_ADDRESS;
/// Sender of the L1 attributes deposit that opens every block.
pub const L1_ATTRIBUTES_DEPOSITOR: Address = Address.fromU256(0xDeaDDEaDDeAdDeAdDEAdDEaddeAddEAdDEAd0001);

/// Every vault a user transaction can credit, in settlement order.
pub const FEE_VAULTS = [_]Address{ SEQUENCER_FEE_VAULT, BASE_FEE_VAULT, L1_FEE_VAULT, OPERATOR_FEE_VAULT };

/// True if `address` is one of `FEE_VAULTS`.
pub fn isFeeVault(address: Address) bool {
    for (FEE_VAULTS) |vault| {
        if (vault.equals(address)) return true;
    }
    return false;
}

/// Ink contracts and accounts on the L1 chain.
pub const L1Contracts = struct {
    system_config_proxy: Address,
    optimism_portal_proxy: Address,
    l1_standard_bridge_proxy: Address,
    dispute_game_factory_proxy: Address,
    batch_inbox: Address,
    batcher: Address,
    proxy_admin_owner: Address,
};

pub const MAINNET_L1 = L1Contracts{
    .system_config_proxy = Address.fromU256(0x62C0a111929fA32ceC2F76aDba54C16aFb6E8364),
    .optimism_portal_proxy = Address.fromU256(0x5d66C1782664115999C47c9fA5cd031f495D3e4F),
    .l1_standard_bridge_proxy = Address.fromU256(0x88FF1e5b602916615391F55854588EFcBB7663f0),
    .dispute_game_factory_proxy = Address.fromU256(0x10d7B35078d3baabB96Dd45a9143B94be65b12CD),
    .batch_inbox = Address.fromU256(0x005969bf0EcbF6eDB6C47E5e94693b1C3651Be97),
    .batcher = Address.fromU256(0x500d7Ea63CF2E501dadaA5feeC1FC19FE2Aa72Ac),
    .proxy_admin_owner = Address.fromU256(0x5a0Aae59D09fccBdDb6C6CcEB07B7279367C3d2A),
};

pub const SEPOLIA_L1 = L1Contracts{
    .system_config_proxy = Address.fromU256(0x05C993e60179f28bF649a2Bb5b00b5F4283bD525),
    .optimism_portal_proxy = Address.fromU256(0x5c1d29C6c9C8b0800692acC95D700bcb4966A1d7),
    .l1_standard_bridge_proxy = Address.fromU256(0x33f60714BbD74d62b66D79213C348614DE51901C),
    .dispute_game_factory_proxy = Address.fromU256(0x860e626c700AF381133D9f4aF31412A2d1DB3D5d),
    .batch_inbox = Address.fromU256(0x004De1914F4f17aC234f5A5Bc8a4072a231d44BF),
    .batcher = Address.fromU256(0x21e57C21530Bc33F12Ba96C9dDC135488365002F),
    .proxy_admin_owner = Address.fromU256(0x1Eb2fFc903729a0F03966B917003800b145F56E2),
};

pub fn l1Contracts(chain: InkChain) L1Contracts {
    return switch (chain) {
        .mainnet => MAINNET_L1,
        .sepolia => SEPOLIA_L1,
    };
}

const testing = std.testing;

test "Ink fee vaults are the OP Stack predeploys" {
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000011), SEQUENCER_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000019), BASE_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001A), L1_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001B), OPERATOR_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000015), L1_BLOCK.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000000F), GAS_PRICE_ORACLE.toU256());
    try testing.expectEqual(@as(usize, 4), FEE_VAULTS.len);
    for (FEE_VAULTS, 0..) |vault, i| {
        try testing.expect(isFeeVault(vault));
        for (FEE_VAULTS[i + 1 ..]) |other| try testing.expect(!vault.equals(other));
    }
    try testing.expect(!isFeeVault(L1_BLOCK));
    try testing.expect(!isFeeVault(L1_ATTRIBUTES_DEPOSITOR));
}

test "Ink L1 contracts differ per network and match the registry" {
    const mainnet = l1Contracts(.mainnet);
    const sepolia = l1Contracts(.sepolia);
    try testing.expectEqual(
        @as(u256, 0x62C0a111929fA32ceC2F76aDba54C16aFb6E8364),
        mainnet.system_config_proxy.toU256(),
    );
    try testing.expectEqual(
        @as(u256, 0x5c1d29C6c9C8b0800692acC95D700bcb4966A1d7),
        sepolia.optimism_portal_proxy.toU256(),
    );
    try testing.expect(!mainnet.system_config_proxy.equals(sepolia.system_config_proxy));
    try testing.expect(!mainnet.batch_inbox.equals(sepolia.batch_inbox));
    try testing.expect(!mainnet.batcher.equals(sepolia.batcher));
    // Batch inbox addresses carry a leading zero byte.
    try testing.expectEqual(@as(u8, 0), mainnet.batch_inbox.bytes[0]);
    try testing.expectEqual(@as(u8, 0), sepolia.batch_inbox.bytes[0]);
}
