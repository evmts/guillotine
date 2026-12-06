//! OP Mainnet and OP Sepolia predeploy, fee-vault, depositor, and L1 contract addresses.
//!
//! Sources:
//! - L2 predeploys: ethereum-optimism/optimism `packages/contracts-bedrock/src/libraries/Predeploys.sol`
//! - Depositor account: `op-node/rollup/derive/l1_block_info.go` (`L1InfoDepositerAddress`)
//! - L1 contracts: superchain-registry @ 864c1508 `superchain/configs/{mainnet,sepolia}/op.toml`

const std = @import("std");
const primitives = @import("voltaire");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const OpChain = hardforks.OpChain;

/// First address of the predeploy namespace `0x4200...0000`..`0x4200...07ff`.
pub const PREDEPLOY_NAMESPACE: u256 = 0x4200000000000000000000000000000000000000;
/// Number of addresses in the predeploy namespace (11 bits).
pub const PREDEPLOY_COUNT: u256 = 2048;

pub const LEGACY_MESSAGE_PASSER: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x00);
pub const DEPLOYER_WHITELIST: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x02);
pub const WETH: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x06);
pub const L2_CROSS_DOMAIN_MESSENGER: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x07);
/// GasPriceOracle: fee getters over `L1_BLOCK` storage.
pub const GAS_PRICE_ORACLE: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x0F);
pub const L2_STANDARD_BRIDGE: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x10);
/// SequencerFeeVault: block coinbase, receives priority fees.
pub const SEQUENCER_FEE_VAULT: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x11);
pub const OPTIMISM_MINTABLE_ERC20_FACTORY: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x12);
pub const L1_BLOCK_NUMBER: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x13);
pub const L2_ERC721_BRIDGE: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x14);
/// L1Block: L1 attributes written by the first transaction of every L2 block.
pub const L1_BLOCK: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x15);
pub const L2_TO_L1_MESSAGE_PASSER: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x16);
pub const OPTIMISM_MINTABLE_ERC721_FACTORY: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x17);
pub const PROXY_ADMIN: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x18);
/// BaseFeeVault: receives `gas_used * base_fee`.
pub const BASE_FEE_VAULT: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x19);
/// L1FeeVault: receives the L1 data fee.
pub const L1_FEE_VAULT: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x1A);
/// OperatorFeeVault (Isthmus+): receives the operator fee.
pub const OPERATOR_FEE_VAULT: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x1B);
pub const SCHEMA_REGISTRY: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x20);
pub const EAS: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x21);
/// OP governance token.
pub const GOVERNANCE_TOKEN: Address = Address.fromU256(PREDEPLOY_NAMESPACE + 0x42);

/// Sender of the L1 attributes deposited transaction.
pub const DEPOSITOR_ACCOUNT: Address = Address.fromU256(0xdeaddeaddeaddeaddeaddeaddeaddeaddead0001);

/// The four fee vaults, in settlement order.
pub const FEE_VAULTS = [_]Address{ SEQUENCER_FEE_VAULT, BASE_FEE_VAULT, L1_FEE_VAULT, OPERATOR_FEE_VAULT };

/// True if `address` lies in the predeploy namespace.
pub fn isPredeploy(address: Address) bool {
    const value = address.toU256();
    return value >= PREDEPLOY_NAMESPACE and value < PREDEPLOY_NAMESPACE + PREDEPLOY_COUNT;
}

/// True if `address` is one of the four fee vaults.
pub fn isFeeVault(address: Address) bool {
    for (FEE_VAULTS) |vault| {
        if (vault.equals(address)) return true;
    }
    return false;
}

/// L1 contracts of one chain.
pub const L1Contracts = struct {
    l1_chain_id: u64,
    system_config: Address,
    optimism_portal: Address,
    l1_standard_bridge: Address,
    dispute_game_factory: Address,
    batch_inbox: Address,
    /// Batcher at the Bedrock transition. `L1Block.batcherHash` is this address left-padded.
    genesis_batcher: Address,
};

pub const MAINNET_L1 = L1Contracts{
    .l1_chain_id = 1,
    .system_config = Address.fromU256(0x229047fed2591dbec1eF1118d64F7aF3dB9EB290),
    .optimism_portal = Address.fromU256(0xbEb5Fc579115071764c7423A4f12eDde41f106Ed),
    .l1_standard_bridge = Address.fromU256(0x99C9fc46f92E8a1c0deC1b1747d010903E884bE1),
    .dispute_game_factory = Address.fromU256(0xe5965Ab5962eDc7477C8520243A95517CD252fA9),
    .batch_inbox = Address.fromU256(0xFF00000000000000000000000000000000000010),
    .genesis_batcher = Address.fromU256(0x6887246668a3b87F54DeB3b94Ba47a6f63F32985),
};

pub const SEPOLIA_L1 = L1Contracts{
    .l1_chain_id = 11_155_111,
    .system_config = Address.fromU256(0x034edD2A225f7f429A63E0f1D2084B9E0A93b538),
    .optimism_portal = Address.fromU256(0x16Fc5058F25648194471939df75CF27A2fdC48BC),
    .l1_standard_bridge = Address.fromU256(0xFBb0621E0B23b5478B630BD55a5f21f67730B0F1),
    .dispute_game_factory = Address.fromU256(0x05F9613aDB30026FFd634f38e5C4dFd30a197Fa1),
    .batch_inbox = Address.fromU256(0xff00000000000000000000000000000011155420),
    .genesis_batcher = Address.fromU256(0x8F23BB38F531600e5d8FDDaAEC41F13FaB46E98c),
};

pub fn l1Contracts(chain: OpChain) L1Contracts {
    return switch (chain) {
        .mainnet => MAINNET_L1,
        .sepolia => SEPOLIA_L1,
    };
}

const testing = std.testing;

test "predeploy addresses match Predeploys.sol" {
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000000F), GAS_PRICE_ORACLE.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000011), SEQUENCER_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000015), L1_BLOCK.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000016), L2_TO_L1_MESSAGE_PASSER.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000019), BASE_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001A), L1_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001B), OPERATOR_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000042), GOVERNANCE_TOKEN.toU256());
    try testing.expectEqual(@as(u8, 0xde), DEPOSITOR_ACCOUNT.bytes[0]);
    try testing.expectEqual(@as(u8, 0x01), DEPOSITOR_ACCOUNT.bytes[19]);
}

test "predeploy namespace and fee vault membership" {
    try testing.expect(isPredeploy(L1_BLOCK));
    try testing.expect(isPredeploy(LEGACY_MESSAGE_PASSER));
    try testing.expect(isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE + 0x7ff)));
    try testing.expect(!isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE + 0x800)));
    try testing.expect(!isPredeploy(Address.fromU256(PREDEPLOY_NAMESPACE - 1)));
    try testing.expect(!isPredeploy(DEPOSITOR_ACCOUNT));
    for (FEE_VAULTS) |vault| {
        try testing.expect(isFeeVault(vault));
        try testing.expect(isPredeploy(vault));
    }
    try testing.expect(!isFeeVault(L1_BLOCK));
}

test "L1 contracts match the superchain registry" {
    const mainnet = l1Contracts(.mainnet);
    try testing.expectEqual(@as(u64, 1), mainnet.l1_chain_id);
    try testing.expectEqual(@as(u8, 0x22), mainnet.system_config.bytes[0]);
    try testing.expectEqual(@as(u8, 0x90), mainnet.system_config.bytes[19]);
    try testing.expectEqual(@as(u8, 0xff), mainnet.batch_inbox.bytes[0]);
    try testing.expectEqual(@as(u8, 0x10), mainnet.batch_inbox.bytes[19]);
    try testing.expectEqual(@as(u8, 0x68), mainnet.genesis_batcher.bytes[0]);
    const sepolia = l1Contracts(.sepolia);
    try testing.expectEqual(@as(u64, 11_155_111), sepolia.l1_chain_id);
    try testing.expectEqual(@as(u8, 0x20), sepolia.batch_inbox.bytes[19]);
    try testing.expect(!mainnet.optimism_portal.equals(sepolia.optimism_portal));
}
