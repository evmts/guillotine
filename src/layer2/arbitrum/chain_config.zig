//! Arbitrum chain configuration, ArbOS versions, canonical addresses, and L1->L2 address aliasing.
//!
//! Reference: Arbitrum Nitro (Offchain Labs)
//! - Chain IDs: Arbitrum One (42161), Arbitrum Sepolia (421614), Arbitrum Nova (42170)
//! - Address aliasing: `(addr + 0x1111000000000000000000000000000000001111) mod 2^160`
//! - ArbOS version reported by `ArbSys.arbOSVersion()` is `55 + versionNumber`.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const Hardfork = primitives.Hardfork;

/// Execution environment family identifier.
pub const ChainType = enum {
    mainnet,
    optimism,
    base,
    arbitrum,
};

/// ArbOS protocol version identifiers matching Arbitrum Nitro upgrades.
pub const ArbOsVersion = enum(u64) {
    /// ArbOS 11 (Shanghai / PUSH0).
    arbos_11 = 11,
    /// ArbOS 20 Atlas (Dencun / EIP-4844 blobs, March 2024).
    arbos_20_atlas = 20,
    /// ArbOS 31 Bianca (Stylus + RIP-7212 P256VERIFY, Sept 2024).
    arbos_31_bianca = 31,
    /// ArbOS 32 Bianca minor release (Sept 2024).
    arbos_32_bianca = 32,
    /// ArbOS 40 Callisto (Pectra / Prague EIP-7702 & BLS12-381, June 2025).
    arbos_40_callisto = 40,

    /// Latest modeled ArbOS version.
    pub const DEFAULT: ArbOsVersion = .arbos_40_callisto;

    /// All modeled ArbOS versions in upgrade order.
    pub const ALL = [_]ArbOsVersion{
        .arbos_11,
        .arbos_20_atlas,
        .arbos_31_bianca,
        .arbos_32_bianca,
        .arbos_40_callisto,
    };

    /// Classic ArbOS version offset used by `ArbSys.arbOSVersion()` (`55 + version`).
    pub const ARBSYS_VERSION_OFFSET: u64 = 55;

    /// Raw ArbOS version number (e.g., 20, 31, 32, 40).
    pub fn versionNumber(self: ArbOsVersion) u64 {
        return @backingInt(self);
    }

    /// Version value returned by `ArbSys.arbOSVersion()` (`55 + versionNumber`).
    pub fn arbSysVersion(self: ArbOsVersion) u64 {
        return ARBSYS_VERSION_OFFSET + self.versionNumber();
    }

    /// Underlying Ethereum execution hardfork for this ArbOS version.
    pub fn toEthHardfork(self: ArbOsVersion) Hardfork {
        return switch (self) {
            .arbos_11 => Hardfork.SHANGHAI,
            .arbos_20_atlas, .arbos_31_bianca, .arbos_32_bianca => Hardfork.CANCUN,
            .arbos_40_callisto => Hardfork.PRAGUE,
        };
    }

    /// True if RIP-7212 P256VERIFY (0x100) is active (ArbOS 31 Bianca onward).
    pub fn hasP256Verify(self: ArbOsVersion) bool {
        return self.isAtLeast(.arbos_31_bianca);
    }

    /// True if EIP-7702 set-code transactions (type 0x04) are enabled (ArbOS 40 Callisto onward).
    pub fn hasEip7702(self: ArbOsVersion) bool {
        return self.isAtLeast(.arbos_40_callisto);
    }

    pub fn isAtLeast(self: ArbOsVersion, target: ArbOsVersion) bool {
        return self.versionNumber() >= target.versionNumber();
    }

    pub fn isBefore(self: ArbOsVersion, target: ArbOsVersion) bool {
        return self.versionNumber() < target.versionNumber();
    }

    pub fn name(self: ArbOsVersion) []const u8 {
        return switch (self) {
            .arbos_11 => "arbos-11",
            .arbos_20_atlas => "arbos-20-atlas",
            .arbos_31_bianca => "arbos-31-bianca",
            .arbos_32_bianca => "arbos-32-bianca",
            .arbos_40_callisto => "arbos-40-callisto",
        };
    }
};

/// Canonical Arbitrum networks.
pub const ArbitrumChain = enum {
    arbitrum_one,
    arbitrum_sepolia,
    arbitrum_nova,

    pub fn chainId(self: ArbitrumChain) u64 {
        return switch (self) {
            .arbitrum_one => 42_161,
            .arbitrum_sepolia => 421_614,
            .arbitrum_nova => 42_170,
        };
    }

    pub fn l1ChainId(self: ArbitrumChain) u64 {
        return switch (self) {
            .arbitrum_one, .arbitrum_nova => 1,
            .arbitrum_sepolia => 11_155_111,
        };
    }

    pub fn name(self: ArbitrumChain) []const u8 {
        return switch (self) {
            .arbitrum_one => "arbitrum-one",
            .arbitrum_sepolia => "arbitrum-sepolia",
            .arbitrum_nova => "arbitrum-nova",
        };
    }

    /// Minimum L2 base fee floor in wei (0.01 gwei on ArbOS 20+ One/Sepolia/Nova).
    pub fn minL2BaseFee(self: ArbitrumChain) u256 {
        return switch (self) {
            .arbitrum_one, .arbitrum_sepolia, .arbitrum_nova => 10_000_000,
        };
    }

    /// Default L2 execution gas speed limit per second (Nitro default 7M gas/s).
    pub fn speedLimitPerSecond(self: ArbitrumChain) u64 {
        return switch (self) {
            .arbitrum_one, .arbitrum_sepolia => 7_000_000,
            .arbitrum_nova => 15_000_000,
        };
    }

    /// Default per-block / gas-pool max limit (32M gas).
    pub fn maxPerBlockGasLimit(self: ArbitrumChain) u64 {
        return switch (self) {
            .arbitrum_one, .arbitrum_sepolia => 32_000_000,
            .arbitrum_nova => 32_000_000,
        };
    }

    /// Default maximum single transaction gas limit (32M gas).
    pub fn maxTxGasLimit(self: ArbitrumChain) u64 {
        return self.maxPerBlockGasLimit();
    }

    /// True when the chain uses an AnyTrust Data Availability Committee (Nova).
    pub fn isAnyTrust(self: ArbitrumChain) bool {
        return self == .arbitrum_nova;
    }

    pub fn fromChainId(chain_id: u64) ?ArbitrumChain {
        return switch (chain_id) {
            42_161 => .arbitrum_one,
            421_614 => .arbitrum_sepolia,
            42_170 => .arbitrum_nova,
            else => null,
        };
    }
};

/// Comptime-friendly Arbitrum configuration: network plus ArbOS protocol version.
pub const ArbitrumConfig = struct {
    chain: ArbitrumChain = .arbitrum_one,
    arbos_version: ArbOsVersion = ArbOsVersion.DEFAULT,

    pub const ARBITRUM_ONE = ArbitrumConfig{
        .chain = .arbitrum_one,
        .arbos_version = ArbOsVersion.DEFAULT,
    };
    pub const ARBITRUM_SEPOLIA = ArbitrumConfig{
        .chain = .arbitrum_sepolia,
        .arbos_version = ArbOsVersion.DEFAULT,
    };
    pub const ARBITRUM_NOVA = ArbitrumConfig{
        .chain = .arbitrum_nova,
        .arbos_version = ArbOsVersion.DEFAULT,
    };
    pub const DEFAULT = ARBITRUM_ONE;

    pub fn chainId(self: ArbitrumConfig) u64 {
        return self.chain.chainId();
    }

    pub fn l1ChainId(self: ArbitrumConfig) u64 {
        return self.chain.l1ChainId();
    }

    pub fn name(self: ArbitrumConfig) []const u8 {
        return self.chain.name();
    }

    pub fn chainType(_: ArbitrumConfig) ChainType {
        return .arbitrum;
    }
};

// ---------------------------------------------------------------------------
// Canonical Arbitrum Precompile & System Account Addresses
// ---------------------------------------------------------------------------

pub const ARBSYS_ADDRESS: Address = Address.fromU256(0x64);
pub const ARBINFO_ADDRESS: Address = Address.fromU256(0x65);
pub const ARB_ADDRESS_TABLE_ADDRESS: Address = Address.fromU256(0x66);
pub const ARBOS_TEST_ADDRESS: Address = Address.fromU256(0x69);
pub const ARB_GAS_INFO_ADDRESS: Address = Address.fromU256(0x6c);
pub const ARB_AGGREGATOR_ADDRESS: Address = Address.fromU256(0x6d);
pub const ARB_RETRYABLE_TX_ADDRESS: Address = Address.fromU256(0x6e);
pub const ARB_STATISTICS_ADDRESS: Address = Address.fromU256(0x6f);

/// Nitro RPC intercepts calls to this virtual address before on-chain EVM execution.
pub const NODE_INTERFACE_RPC_ADDRESS: Address = Address.fromU256(0xc8);

/// Nitro default batch poster / sequencer aggregator address (`0xA4B0...sequencer`).
pub const BATCH_POSTER_ADDRESS: Address =
    Address.fromU256(0xA4B000000000000000000073657175656e636572);
/// Nitro L1 pricer funds pool address (`0xA4B0...00f6`).
pub const L1_PRICER_FUNDS_POOL_ADDRESS: Address =
    Address.fromU256(0xA4B00000000000000000000000000000000000f6);
/// ArbOS system address: the sender of internal (0x6a) transactions.
pub const ARBOS_ADDRESS: Address =
    Address.fromU256(0xA4B05FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF);

/// Nitro `RetryableEscrowAddress`: the account holding a ticket's call value,
/// `keccak256("retryable escrow" ++ ticket_id)[12..32]`.
pub fn retryableEscrowAddress(ticket_id: [32]u8) Address {
    var hasher = std.crypto.hash.sha3.Keccak256.init(.{});
    hasher.update("retryable escrow");
    hasher.update(&ticket_id);
    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return Address{ .bytes = hash[12..32].* };
}

/// Default retryable ticket lifetime in seconds (7 days = 604,800s).
pub const RETRYABLE_LIFETIME_SECONDS: u64 = 7 * 24 * 60 * 60;

// ---------------------------------------------------------------------------
// L1 -> L2 Address Aliasing
// ---------------------------------------------------------------------------

/// Constant offset added modulo 2^160 for L1 contract -> L2 sender aliasing.
pub const ADDRESS_ALIAS_OFFSET: u160 = 0x1111000000000000000000000000000000001111;

/// Apply Arbitrum's L1->L2 address alias: `(l1_address + 0x1111...1111) mod 2^160`.
pub fn applyL1ToL2Alias(l1_address: Address) Address {
    const raw: u160 = @intCast(l1_address.toU256());
    const aliased: u160 = raw +% ADDRESS_ALIAS_OFFSET;
    return Address.fromU256(@as(u256, aliased));
}

/// Undo Arbitrum's L1->L2 address alias: `(l2_address - 0x1111...1111) mod 2^160`.
pub fn undoL1ToL2Alias(l2_address: Address) Address {
    const raw: u160 = @intCast(l2_address.toU256());
    const unaliased: u160 = raw -% ADDRESS_ALIAS_OFFSET;
    return Address.fromU256(@as(u256, unaliased));
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "Arbitrum chain IDs and lookup" {
    try testing.expectEqual(@as(u64, 42_161), ArbitrumChain.arbitrum_one.chainId());
    try testing.expectEqual(@as(u64, 421_614), ArbitrumChain.arbitrum_sepolia.chainId());
    try testing.expectEqual(@as(u64, 42_170), ArbitrumChain.arbitrum_nova.chainId());
    try testing.expectEqual(@as(u64, 1), ArbitrumChain.arbitrum_one.l1ChainId());
    try testing.expectEqual(@as(u64, 11_155_111), ArbitrumChain.arbitrum_sepolia.l1ChainId());
    try testing.expectEqual(@as(u64, 1), ArbitrumChain.arbitrum_nova.l1ChainId());

    try testing.expectEqual(ArbitrumChain.arbitrum_one, ArbitrumChain.fromChainId(42_161).?);
    try testing.expectEqual(ArbitrumChain.arbitrum_sepolia, ArbitrumChain.fromChainId(421_614).?);
    try testing.expectEqual(ArbitrumChain.arbitrum_nova, ArbitrumChain.fromChainId(42_170).?);
    try testing.expect(ArbitrumChain.fromChainId(1) == null);
    try testing.expect(ArbitrumChain.arbitrum_nova.isAnyTrust());
    try testing.expect(!ArbitrumChain.arbitrum_one.isAnyTrust());
}

test "ArbOsVersion ordering, ArbSys version offset, and hardfork mapping" {
    for (ArbOsVersion.ALL[0 .. ArbOsVersion.ALL.len - 1], ArbOsVersion.ALL[1..]) |prev, next| {
        try testing.expect(prev.isBefore(next));
        try testing.expect(next.isAtLeast(prev));
    }
    try testing.expectEqual(@as(u64, 75), ArbOsVersion.arbos_20_atlas.arbSysVersion());
    try testing.expectEqual(@as(u64, 86), ArbOsVersion.arbos_31_bianca.arbSysVersion());
    try testing.expectEqual(@as(u64, 87), ArbOsVersion.arbos_32_bianca.arbSysVersion());
    try testing.expectEqual(@as(u64, 95), ArbOsVersion.arbos_40_callisto.arbSysVersion());

    try testing.expectEqual(Hardfork.SHANGHAI, ArbOsVersion.arbos_11.toEthHardfork());
    try testing.expectEqual(Hardfork.CANCUN, ArbOsVersion.arbos_20_atlas.toEthHardfork());
    try testing.expectEqual(Hardfork.CANCUN, ArbOsVersion.arbos_32_bianca.toEthHardfork());
    try testing.expectEqual(Hardfork.PRAGUE, ArbOsVersion.arbos_40_callisto.toEthHardfork());

    try testing.expect(!ArbOsVersion.arbos_20_atlas.hasP256Verify());
    try testing.expect(ArbOsVersion.arbos_31_bianca.hasP256Verify());
    try testing.expect(!ArbOsVersion.arbos_32_bianca.hasEip7702());
    try testing.expect(ArbOsVersion.arbos_40_callisto.hasEip7702());
}

test "L1 to L2 address aliasing bijection and modulo 2^160 wraparound" {
    const zero = Address.fromU256(0);
    const aliased_zero = applyL1ToL2Alias(zero);
    try testing.expectEqual(@as(u256, ADDRESS_ALIAS_OFFSET), aliased_zero.toU256());
    try testing.expect(undoL1ToL2Alias(aliased_zero).equals(zero));

    // Max u160 wraps cleanly modulo 2^160.
    const max_addr = Address.fromU256(std.math.maxInt(u160));
    const aliased_max = applyL1ToL2Alias(max_addr);
    const expected_max: u256 = 0x1111000000000000000000000000000000001110;
    try testing.expectEqual(expected_max, aliased_max.toU256());
    try testing.expect(undoL1ToL2Alias(aliased_max).equals(max_addr));

    // Known L1 Gateway Router address vector.
    const sample = Address.fromU256(0x72Ce9c846789fdB6fC1f34aC4AD25Dd9ef7031ef);
    const aliased_sample = applyL1ToL2Alias(sample);
    try testing.expectEqual(
        @as(u256, 0x83df9c846789fdb6fc1f34ac4ad25dd9ef704300),
        aliased_sample.toU256(),
    );
    try testing.expect(undoL1ToL2Alias(aliased_sample).equals(sample));
}

test "ArbitrumConfig comptime defaults and precompile addresses" {
    comptime {
        if (ArbitrumConfig.ARBITRUM_ONE.chainId() != 42_161) @compileError("wrong Arb One chain id");
        if (ArbitrumConfig.ARBITRUM_SEPOLIA.chainId() != 421_614) @compileError("wrong Sepolia chain id");
        if (ArbitrumConfig.ARBITRUM_NOVA.chainId() != 42_170) @compileError("wrong Nova chain id");
        if (ArbitrumConfig.DEFAULT.chainType() != ChainType.arbitrum) @compileError("wrong chain type");
    }
    try testing.expectEqual(@as(u256, 0x64), ARBSYS_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x65), ARBINFO_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x66), ARB_ADDRESS_TABLE_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x69), ARBOS_TEST_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x6c), ARB_GAS_INFO_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x6d), ARB_AGGREGATOR_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x6e), ARB_RETRYABLE_TX_ADDRESS.toU256());
    try testing.expectEqual(@as(u256, 0x6f), ARB_STATISTICS_ADDRESS.toU256());
}
