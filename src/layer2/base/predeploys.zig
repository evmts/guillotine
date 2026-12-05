//! Base L2 predeploy, system, and upgrade addresses.
//!
//! Mirrors base/base `crates/common/consensus/src/predeploys.rs` and needlefish
//! `src/common/consensus/predeploys.zig`.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;

fn addr(comptime hex: *const [40]u8) Address {
    var out: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid hex address");
    return Address{ .bytes = out };
}

pub const LEGACY_MESSAGE_PASSER: Address = addr("4200000000000000000000000000000000000000");
pub const DEPLOYER_WHITELIST: Address = addr("4200000000000000000000000000000000000002");
pub const LEGACY_ERC20_ETH: Address = addr("DeadDeAddeAddEAddeadDEaDDEAdDeaDDeAD0000");
pub const WETH9: Address = addr("4200000000000000000000000000000000000006");
pub const L2_CROSS_DOMAIN_MESSENGER: Address = addr("4200000000000000000000000000000000000007");
pub const GAS_PRICE_ORACLE: Address = addr("420000000000000000000000000000000000000F");
pub const L2_STANDARD_BRIDGE: Address = addr("4200000000000000000000000000000000000010");
pub const SEQUENCER_FEE_VAULT: Address = addr("4200000000000000000000000000000000000011");
pub const BASE_MINTABLE_ERC20_FACTORY: Address = addr("4200000000000000000000000000000000000012");
pub const L1_BLOCK_NUMBER: Address = addr("4200000000000000000000000000000000000013");
pub const L2_ERC721_BRIDGE: Address = addr("4200000000000000000000000000000000000014");
pub const L1_BLOCK_INFO: Address = addr("4200000000000000000000000000000000000015");
pub const L2_TO_L1_MESSAGE_PASSER: Address = addr("4200000000000000000000000000000000000016");
pub const BASE_MINTABLE_ERC721_FACTORY: Address = addr("4200000000000000000000000000000000000017");
pub const PROXY_ADMIN: Address = addr("4200000000000000000000000000000000000018");
pub const BASE_FEE_VAULT: Address = addr("4200000000000000000000000000000000000019");
pub const L1_FEE_VAULT: Address = addr("420000000000000000000000000000000000001A");
pub const OPERATOR_FEE_VAULT: Address = addr("420000000000000000000000000000000000001B");
pub const SCHEMA_REGISTRY: Address = addr("4200000000000000000000000000000000000020");
pub const EAS: Address = addr("4200000000000000000000000000000000000021");
pub const CROSS_L2_INBOX: Address = addr("4200000000000000000000000000000000000022");
pub const L2_TO_L2_XDM: Address = addr("4200000000000000000000000000000000000023");
/// Denim BaseTime metadata predeploy proxy.
pub const BASE_TIME: Address = addr("4200000000000000000000000000000000000030");
pub const GOVERNANCE_TOKEN: Address = addr("4200000000000000000000000000000000000042");
/// EIP-4788 beacon roots contract (same address as on L1).
pub const BEACON_BLOCK_ROOT: Address = addr("000F3df6D732807Ef1319fB7B8bB8522d0Beac02");

/// All 25 canonical Base predeploys.
pub const ALL = [_]Address{
    LEGACY_MESSAGE_PASSER,
    DEPLOYER_WHITELIST,
    LEGACY_ERC20_ETH,
    WETH9,
    L2_CROSS_DOMAIN_MESSENGER,
    GAS_PRICE_ORACLE,
    L2_STANDARD_BRIDGE,
    SEQUENCER_FEE_VAULT,
    BASE_MINTABLE_ERC20_FACTORY,
    L1_BLOCK_NUMBER,
    L2_ERC721_BRIDGE,
    L1_BLOCK_INFO,
    L2_TO_L1_MESSAGE_PASSER,
    BASE_MINTABLE_ERC721_FACTORY,
    PROXY_ADMIN,
    BASE_FEE_VAULT,
    L1_FEE_VAULT,
    OPERATOR_FEE_VAULT,
    SCHEMA_REGISTRY,
    EAS,
    CROSS_L2_INBOX,
    L2_TO_L2_XDM,
    BASE_TIME,
    GOVERNANCE_TOKEN,
    BEACON_BLOCK_ROOT,
};

/// Sender of every L1-attributes and system deposit.
pub const DEPOSITOR_ACCOUNT: Address = addr("DeaDDEaDDeAdDeAdDEAdDEaddeAddEAdDEAd0001");
/// EIP-4788 / EIP-2935 system caller address.
pub const SYSTEM_ADDRESS: Address = addr("fffffffffffffffffffffffffffffffffffffffe");
/// EIP-2935 historical block hashes storage contract (Isthmus+).
pub const HISTORY_STORAGE: Address = addr("0000f90827f1c53a10cb7a02335b175320002935");
/// Canyon CREATE2 deployer force-deployed on the Canyon activation block.
pub const CREATE2_DEPLOYER: Address = addr("13b0d85ccb8bf860b6b79af3029fca081ae9bef2");
/// Denim BaseTime implementation address.
pub const BASE_TIME_IMPLEMENTATION: Address = addr("c0d3c0d3c0d3c0d3c0d3c0d3c0d3c0d3c0d30030");

/// Base Beryl ActivationRegistry admin addresses.
pub const MAINNET_BERYL_ACTIVATION_ADMIN: Address = addr("cE3a3bEE7E72E2A24079f3c0Cb3b97740ED425A9");
pub const SEPOLIA_BERYL_ACTIVATION_ADMIN: Address = addr("5F43072722f59964d886CBb507F6a85ca0759D42");

/// True if `candidate` is one of the 25 canonical Base predeploys.
pub fn isPredeploy(candidate: Address) bool {
    for (ALL) |predeploy| {
        if (std.mem.eql(u8, &predeploy.bytes, &candidate.bytes)) return true;
    }
    return false;
}

const testing = std.testing;

test "predeploys table has 25 distinct canonical addresses" {
    try testing.expectEqual(@as(usize, 25), ALL.len);
    for (ALL, 0..) |a, i| {
        for (ALL[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, &a.bytes, &b.bytes));
        }
    }
    try testing.expect(isPredeploy(BASE_TIME));
    try testing.expect(isPredeploy(L2_TO_L1_MESSAGE_PASSER));
    try testing.expect(isPredeploy(BEACON_BLOCK_ROOT));
    try testing.expect(!isPredeploy(DEPOSITOR_ACCOUNT));
    try testing.expect(!isPredeploy(CREATE2_DEPLOYER));
    try testing.expectEqual(@as(u8, 0x30), BASE_TIME.bytes[19]);
}
