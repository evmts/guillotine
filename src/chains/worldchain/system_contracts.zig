//! Canonical World Chain predeploy, fee-vault, PBH and L1 contract addresses.
//!
//! Sources:
//! - OP Stack predeploys: `src/layer2/optimism/constants.zig` (op-revm `constants.rs`).
//! - PBH: `worldcoin/world-chain` `crates/cli/src/cli.rs` (`pbh.entrypoint`,
//!   `pbh.world_id`, `pbh.signature_aggregator` defaults per network).
//! - ERC-4337 EntryPoint v0.7: `PBHEntryPoint.entryPoint()` on World Chain Mainnet.
//! - L1 contracts: `superchain-registry` `superchain/configs/{mainnet,sepolia}/worldchain.toml`.

const std = @import("std");
const primitives = @import("voltaire");
const op_constants = @import("../../layer2/optimism/constants.zig");
const hardforks = @import("hardforks.zig");

pub const Address = primitives.Address;
pub const WorldChain = hardforks.WorldChain;

/// `L1Block` predeploy: L1 attributes read by the L1 data fee and operator fee formulas.
pub const L1_BLOCK: Address = op_constants.L1_BLOCK_ADDRESS;
/// `GasPriceOracle` predeploy.
pub const GAS_PRICE_ORACLE: Address = op_constants.GAS_PRICE_ORACLE_ADDRESS;
/// `SequencerFeeVault` predeploy: block coinbase, receives priority fees.
pub const SEQUENCER_FEE_VAULT: Address = op_constants.SEQUENCER_FEE_VAULT_ADDRESS;
/// `BaseFeeVault` predeploy: receives the L2 base fee (not burned).
pub const BASE_FEE_VAULT: Address = op_constants.BASE_FEE_VAULT_ADDRESS;
/// `L1FeeVault` predeploy: receives the L1 data fee.
pub const L1_FEE_VAULT: Address = op_constants.L1_FEE_VAULT_ADDRESS;
/// `OperatorFeeVault` predeploy (Isthmus onward): receives the operator fee.
pub const OPERATOR_FEE_VAULT: Address = op_constants.OPERATOR_FEE_VAULT_ADDRESS;
/// `L2CrossDomainMessenger` predeploy.
pub const L2_CROSS_DOMAIN_MESSENGER: Address = op_constants.L2_CROSS_DOMAIN_MESSENGER_ADDRESS;

/// `PBHEntryPoint` proxy: target of every PBH transaction, same address on both networks.
pub const PBH_ENTRY_POINT: Address = Address.fromU256(0x0000000000A21818Ee9F93BB4f2AAad305b5397C);
/// ERC-4337 `EntryPoint` v0.7 that `PBHEntryPoint.handleAggregatedOps` relays bundles to.
pub const ERC4337_ENTRY_POINT: Address = Address.fromU256(0x0000000071727De22E5E9d8BAf0edAc6f37da032);

/// Mainnet `PBHSignatureAggregator`.
pub const MAINNET_PBH_SIGNATURE_AGGREGATOR: Address =
    Address.fromU256(0xd21306C75C956142c73c0C3BAb282Be68595081E);
/// Sepolia `PBHSignatureAggregator`.
pub const SEPOLIA_PBH_SIGNATURE_AGGREGATOR: Address =
    Address.fromU256(0x8af27Ee9AF538C48C7D2a2c8BD6a40eF830e2489);
/// Mainnet bridged World ID (`OpWorldID`) holding the latest identity tree root.
pub const MAINNET_WORLD_ID: Address = Address.fromU256(0x047eE5313F98E26Cc8177fA38877cB36292D2364);
/// Sepolia bridged World ID.
pub const SEPOLIA_WORLD_ID: Address = Address.fromU256(0xE177F37AF0A862A02edFEa4F59C02668E9d0aAA4);

/// Mainnet L1 batch inbox (`batch_inbox_addr`).
pub const MAINNET_BATCH_INBOX: Address = Address.fromU256(0xff00000000000000000000000000000000000480);
/// Sepolia L1 batch inbox.
pub const SEPOLIA_BATCH_INBOX: Address = Address.fromU256(0xFf00000000000000000000000000000000484752);
/// Mainnet L1 `SystemConfigProxy`.
pub const MAINNET_SYSTEM_CONFIG: Address = Address.fromU256(0x6ab0777fD0e609CE58F939a7F70Fe41F5Aa6300A);
/// Sepolia L1 `SystemConfigProxy`.
pub const SEPOLIA_SYSTEM_CONFIG: Address = Address.fromU256(0x166F9406e79A656f12F05247fb8F5DfA6155bCBF);
/// Mainnet L1 `OptimismPortalProxy`.
pub const MAINNET_OPTIMISM_PORTAL: Address = Address.fromU256(0xd5ec14a83B7d95BE1E2Ac12523e2dEE12Cbeea6C);
/// Sepolia L1 `OptimismPortalProxy`.
pub const SEPOLIA_OPTIMISM_PORTAL: Address = Address.fromU256(0xFf6EBa109271fe6d4237EeeD4bAb1dD9A77dD1A4);

/// PBH contract addresses of one network.
pub const PbhContracts = struct {
    entry_point: Address,
    signature_aggregator: Address,
    world_id: Address,
};

/// PBH contract addresses the World Chain builder uses on `chain`.
pub fn pbhContracts(chain: WorldChain) PbhContracts {
    return switch (chain) {
        .mainnet => .{
            .entry_point = PBH_ENTRY_POINT,
            .signature_aggregator = MAINNET_PBH_SIGNATURE_AGGREGATOR,
            .world_id = MAINNET_WORLD_ID,
        },
        .sepolia => .{
            .entry_point = PBH_ENTRY_POINT,
            .signature_aggregator = SEPOLIA_PBH_SIGNATURE_AGGREGATOR,
            .world_id = SEPOLIA_WORLD_ID,
        },
    };
}

/// L1 batch inbox of `chain`.
pub fn batchInbox(chain: WorldChain) Address {
    return switch (chain) {
        .mainnet => MAINNET_BATCH_INBOX,
        .sepolia => SEPOLIA_BATCH_INBOX,
    };
}

/// True for the four fee vaults a user transaction credits.
pub fn isFeeVault(address: Address) bool {
    return address.equals(SEQUENCER_FEE_VAULT) or address.equals(BASE_FEE_VAULT) or
        address.equals(L1_FEE_VAULT) or address.equals(OPERATOR_FEE_VAULT);
}

const testing = std.testing;

test "World Chain predeploys are the OP Stack 0x4200.. addresses" {
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000015), L1_BLOCK.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000011), SEQUENCER_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x4200000000000000000000000000000000000019), BASE_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001A), L1_FEE_VAULT.toU256());
    try testing.expectEqual(@as(u256, 0x420000000000000000000000000000000000001B), OPERATOR_FEE_VAULT.toU256());
    try testing.expect(isFeeVault(BASE_FEE_VAULT));
    try testing.expect(isFeeVault(OPERATOR_FEE_VAULT));
    try testing.expect(!isFeeVault(L1_BLOCK));
    try testing.expect(!isFeeVault(PBH_ENTRY_POINT));
}

test "World Chain PBH contracts match the world-chain node defaults" {
    const mainnet = pbhContracts(.mainnet);
    const sepolia = pbhContracts(.sepolia);
    try testing.expect(mainnet.entry_point.equals(sepolia.entry_point));
    try testing.expectEqual(@as(u8, 0x00), PBH_ENTRY_POINT.bytes[0]);
    try testing.expectEqual(@as(u8, 0xA2), PBH_ENTRY_POINT.bytes[5]);
    try testing.expectEqual(@as(u8, 0x7C), PBH_ENTRY_POINT.bytes[19]);
    try testing.expectEqual(@as(u8, 0xd2), mainnet.signature_aggregator.bytes[0]);
    try testing.expectEqual(@as(u8, 0x1E), mainnet.signature_aggregator.bytes[19]);
    try testing.expectEqual(@as(u8, 0x8a), sepolia.signature_aggregator.bytes[0]);
    try testing.expectEqual(@as(u8, 0x04), mainnet.world_id.bytes[0]);
    try testing.expectEqual(@as(u8, 0xE1), sepolia.world_id.bytes[0]);
    try testing.expect(!mainnet.signature_aggregator.equals(sepolia.signature_aggregator));
    try testing.expect(!mainnet.world_id.equals(sepolia.world_id));
    try testing.expectEqual(@as(u8, 0x71), ERC4337_ENTRY_POINT.bytes[4]);
}

test "World Chain batch inbox encodes the chain ID" {
    try testing.expectEqual(@as(u8, 0xff), batchInbox(.mainnet).bytes[0]);
    try testing.expectEqual(@as(u8, 0x04), batchInbox(.mainnet).bytes[18]);
    try testing.expectEqual(@as(u8, 0x80), batchInbox(.mainnet).bytes[19]);
    try testing.expectEqual(@as(u8, 0x52), batchInbox(.sepolia).bytes[19]);
    try testing.expect(!MAINNET_SYSTEM_CONFIG.equals(SEPOLIA_SYSTEM_CONFIG));
    try testing.expect(!MAINNET_OPTIMISM_PORTAL.equals(SEPOLIA_OPTIMISM_PORTAL));
}
