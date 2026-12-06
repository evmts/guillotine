//! Canonical BSC system contract addresses and protocol accounts.
//!
//! Source: `bnb-chain/bsc` `core/systemcontracts/const.go` and
//! `consensus/consensus.go` (`SystemAddress`).

const std = @import("std");
const primitives = @import("voltaire");

pub const Address = primitives.Address;

/// BSCValidatorSet: receives block fees through `deposit(address)` and applies the BEP-95 burn.
pub const VALIDATOR_SET: Address = Address.fromU256(0x1000);
/// SlashIndicator.
pub const SLASH_INDICATOR: Address = Address.fromU256(0x1001);
/// SystemReward.
pub const SYSTEM_REWARD: Address = Address.fromU256(0x1002);
/// TendermintLightClient.
pub const LIGHT_CLIENT: Address = Address.fromU256(0x1003);
/// TokenHub.
pub const TOKEN_HUB: Address = Address.fromU256(0x1004);
/// RelayerIncentivize.
pub const RELAYER_INCENTIVIZE: Address = Address.fromU256(0x1005);
/// RelayerHub.
pub const RELAYER_HUB: Address = Address.fromU256(0x1006);
/// GovHub.
pub const GOV_HUB: Address = Address.fromU256(0x1007);
/// TokenManager.
pub const TOKEN_MANAGER: Address = Address.fromU256(0x1008);
/// CrossChain.
pub const CROSS_CHAIN: Address = Address.fromU256(0x2000);
/// Staking (legacy cross-chain staking).
pub const STAKING: Address = Address.fromU256(0x2001);
/// StakeHub (BEP-294 native staking).
pub const STAKE_HUB: Address = Address.fromU256(0x2002);
/// StakeCredit implementation.
pub const STAKE_CREDIT: Address = Address.fromU256(0x2003);
/// BSCGovernor.
pub const GOVERNOR: Address = Address.fromU256(0x2004);
/// GovToken.
pub const GOV_TOKEN: Address = Address.fromU256(0x2005);
/// BSCTimelock.
pub const TIMELOCK: Address = Address.fromU256(0x2006);
/// PaymentLane.
pub const PAYMENT_LANE: Address = Address.fromU256(0x2007);
/// TokenRecoverPortal.
pub const TOKEN_RECOVER_PORTAL: Address = Address.fromU256(0x3000);

/// Every system contract in `core/systemcontracts/const.go` order.
pub const ALL = [_]Address{
    VALIDATOR_SET, SLASH_INDICATOR,      SYSTEM_REWARD, LIGHT_CLIENT,
    TOKEN_HUB,     RELAYER_INCENTIVIZE,  RELAYER_HUB,   GOV_HUB,
    TOKEN_MANAGER, CROSS_CHAIN,          STAKING,       STAKE_HUB,
    STAKE_CREDIT,  GOVERNOR,             GOV_TOKEN,     TIMELOCK,
    PAYMENT_LANE,  TOKEN_RECOVER_PORTAL,
};

/// Parlia fee escrow account `0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE`: every
/// transaction fee is credited here, then swept to `VALIDATOR_SET` at block end.
pub const SYSTEM_ADDRESS: Address = Address{
    .bytes = .{
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
    },
};

/// BEP-95 burn sink `0x000000000000000000000000000000000000dEaD`.
pub const BURN_ADDRESS: Address = Address.fromU256(0xdead);

/// `deposit(address)` selector of BSCValidatorSet (`keccak256("deposit(address)")[0..4]`).
pub const DEPOSIT_SELECTOR = [4]u8{ 0xf3, 0x40, 0xfa, 0x01 };

/// True when `address` is one of the BSC system contracts.
pub fn isSystemContract(address: Address) bool {
    for (ALL) |contract| {
        if (contract.equals(address)) return true;
    }
    return false;
}

/// ABI-encode `deposit(validator)` calldata for the BSCValidatorSet system transaction.
pub fn encodeDeposit(validator: Address) [36]u8 {
    var out: [36]u8 = @splat(0);
    @memcpy(out[0..4], &DEPOSIT_SELECTOR);
    @memcpy(out[16..36], &validator.bytes);
    return out;
}

const testing = std.testing;

test "BSC system contract addresses match core/systemcontracts/const.go" {
    try testing.expectEqual(@as(u8, 0x10), VALIDATOR_SET.bytes[18]);
    try testing.expectEqual(@as(u8, 0x00), VALIDATOR_SET.bytes[19]);
    try testing.expectEqual(@as(u8, 0x08), TOKEN_MANAGER.bytes[19]);
    try testing.expectEqual(@as(u8, 0x20), STAKE_HUB.bytes[18]);
    try testing.expectEqual(@as(u8, 0x02), STAKE_HUB.bytes[19]);
    try testing.expectEqual(@as(usize, 18), ALL.len);
    for (ALL, 0..) |a, i| {
        try testing.expect(isSystemContract(a));
        for (ALL[i + 1 ..]) |b| try testing.expect(!a.equals(b));
    }
    try testing.expect(!isSystemContract(SYSTEM_ADDRESS));
    try testing.expect(!isSystemContract(BURN_ADDRESS));
    try testing.expectEqual(@as(u8, 0xde), BURN_ADDRESS.bytes[18]);
    try testing.expectEqual(@as(u8, 0xad), BURN_ADDRESS.bytes[19]);
    try testing.expectEqual(@as(u8, 0xfe), SYSTEM_ADDRESS.bytes[19]);
}

test "BSC deposit(address) selector and calldata" {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash("deposit(address)", &hash, .{});
    try testing.expectEqualSlices(u8, hash[0..4], &DEPOSIT_SELECTOR);
    const data = encodeDeposit(Address.fromU256(0xB0B));
    try testing.expectEqualSlices(u8, &DEPOSIT_SELECTOR, data[0..4]);
    try testing.expectEqual(@as(u8, 0x0b), data[34]);
    try testing.expectEqual(@as(u8, 0x0b), data[35]);
    for (data[4..34]) |byte| try testing.expectEqual(@as(u8, 0), byte);
}
