//! Arc (Circle) networks, Arc hardforks and their activation schedule.
//!
//! Source: `circlefin/arc-node` v0.9.0 (`69280c04`), `crates/shared/src/chain_ids.rs`,
//! `crates/execution-config/src/hardforks.rs`, `crates/execution-config/src/chainspec.rs`
//! and `docs/hardforks.md`.
//!
//! arc-node v0.9.0 dropped every pre-Zero6 code path, so this package starts at
//! Zero6: `Schedule.specAt` returns `error.PreZero6Timestamp` before it. Every
//! Ethereum fork through Osaka is active from Zero6 on both networks (Mainnet
//! `osakaTime = 0`, Testnet Osaka `1779890400` < Zero6 `1779894517`).

const std = @import("std");
const primitives = @import("voltaire");

pub const Hardfork = primitives.Hardfork;

pub const MAINNET_CHAIN_ID: u64 = 5_042;
pub const TESTNET_CHAIN_ID: u64 = 5_042_002;

/// EIP-7825 per-transaction gas cap; arc-node keeps revm's Osaka value.
pub const TX_GAS_LIMIT_CAP: u64 = 16_777_216;
/// Malachite BFT target block time (ADR-0007 `targetBlockTimeMs`).
pub const BLOCK_TIME_MS: u64 = 500;
/// `BlockGasLimitConfig::new(min, max, default)` for Mainnet and Testnet.
pub const BLOCK_GAS_LIMIT_MIN: u64 = 10_000_000;
pub const BLOCK_GAS_LIMIT_MAX: u64 = 200_000_000;
pub const BLOCK_GAS_LIMIT_DEFAULT: u64 = 30_000_000;

/// Arc hardforks this package executes, in activation order.
pub const ArcSpecId = enum(u8) {
    /// PQ precompile, uniform 200-gas early-revert penalty, EIP-2929-aware precompile storage.
    ZERO6,
    /// CallFrom precompile (`0x1800...03`), fail-closed SELFDESTRUCT blocklist reads.
    ZERO7,
    /// Delegatecall penalty, precompile debits may empty an account, beneficiary checks.
    ZERO8,
    /// Ed25519 precompile (`0x1800...06`), value-bearing CREATE to a blocklisted address rejected.
    ZERO9,

    pub const ALL = [_]ArcSpecId{ .ZERO6, .ZERO7, .ZERO8, .ZERO9 };
    /// Fork live on Mainnet when this package was pinned (2026-12-06; Zero9 is `1797346800`).
    pub const DEFAULT: ArcSpecId = .ZERO8;

    pub fn isAtLeast(self: ArcSpecId, other: ArcSpecId) bool {
        return @backingInt(self) >= @backingInt(other);
    }

    pub fn slug(self: ArcSpecId) []const u8 {
        return switch (self) {
            .ZERO6 => "zero6",
            .ZERO7 => "zero7",
            .ZERO8 => "zero8",
            .ZERO9 => "zero9",
        };
    }

    /// revm spec arc-node runs under this fork.
    pub fn toEthHardfork(_: ArcSpecId) Hardfork {
        return .OSAKA;
    }

    /// `check_can_decr_account`: from Zero8 a precompile debit may leave an empty account.
    pub fn debitMayEmptyAccount(self: ArcSpecId) bool {
        return self.isAtLeast(.ZERO8);
    }

    /// `check_delegatecall`: from Zero8 a delegatecall into a stateful precompile pays the
    /// 200-gas early-revert penalty.
    pub fn delegatecallPaysPenalty(self: ArcSpecId) bool {
        return self.isAtLeast(.ZERO8);
    }

    /// CallFrom subcall precompile (`0x1800...03`) is registered.
    pub fn callFromActive(self: ArcSpecId) bool {
        return self.isAtLeast(.ZERO7);
    }

    /// Ed25519 precompile (`0x1800...06`) is registered.
    pub fn ed25519Active(self: ArcSpecId) bool {
        return self.isAtLeast(.ZERO9);
    }

    /// `check_blocklist`: a value-bearing CREATE whose deploy address is blocklisted is invalid.
    pub fn checksCreateAddressBlocklist(self: ArcSpecId) bool {
        return self.isAtLeast(.ZERO9);
    }
};

pub const ScheduleError = error{PreZero6Timestamp};

/// Timestamp activation schedule of one network.
pub const Schedule = struct {
    /// First timestamp at which Zero6 rules apply (Mainnet: genesis).
    zero6: u64,
    zero7: u64,
    zero8: u64,
    zero9: u64,

    pub fn activation(self: Schedule, spec: ArcSpecId) u64 {
        return switch (spec) {
            .ZERO6 => self.zero6,
            .ZERO7 => self.zero7,
            .ZERO8 => self.zero8,
            .ZERO9 => self.zero9,
        };
    }

    /// Latest fork active at `timestamp`.
    pub fn specAt(self: Schedule, timestamp: u64) ScheduleError!ArcSpecId {
        if (timestamp >= self.zero9) return .ZERO9;
        if (timestamp >= self.zero8) return .ZERO8;
        if (timestamp >= self.zero7) return .ZERO7;
        if (timestamp >= self.zero6) return .ZERO6;
        return error.PreZero6Timestamp;
    }
};

/// Mainnet: Zero3..Zero6 at genesis (`1778544000`), Zero7 and Zero8 together.
pub const MAINNET = Schedule{
    .zero6 = 1_778_544_000,
    .zero7 = 1_789_052_400,
    .zero8 = 1_789_052_400,
    .zero9 = 1_797_346_800,
};

/// Testnet: Zero5 and Zero6 share `1779894517`.
pub const TESTNET = Schedule{
    .zero6 = 1_779_894_517,
    .zero7 = 1_781_791_200,
    .zero8 = 1_788_447_600,
    .zero9 = 1_796_655_600,
};

pub const ArcChain = enum {
    mainnet,
    testnet,

    pub fn chainId(self: ArcChain) u64 {
        return switch (self) {
            .mainnet => MAINNET_CHAIN_ID,
            .testnet => TESTNET_CHAIN_ID,
        };
    }

    pub fn name(self: ArcChain) []const u8 {
        return switch (self) {
            .mainnet => "arc",
            .testnet => "arc-testnet",
        };
    }

    pub fn schedule(self: ArcChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }
};

/// `protocol_config::expected_gas_limit`: the header gas limit a block must carry.
/// `configured` is `ProtocolConfig.feeParams().blockGasLimit`, null when the call
/// failed or the value does not fit in 64 bits.
pub fn expectedBlockGasLimit(configured: ?u64) u64 {
    const value = configured orelse return BLOCK_GAS_LIMIT_DEFAULT;
    if (value < BLOCK_GAS_LIMIT_MIN or value > BLOCK_GAS_LIMIT_MAX) return BLOCK_GAS_LIMIT_DEFAULT;
    return value;
}

const testing = std.testing;

test "Arc schedule matches arc-node v0.9.0 hardforks.rs" {
    try testing.expectError(error.PreZero6Timestamp, MAINNET.specAt(MAINNET.zero6 - 1));
    try testing.expectEqual(ArcSpecId.ZERO6, try MAINNET.specAt(MAINNET.zero6));
    try testing.expectEqual(ArcSpecId.ZERO6, try MAINNET.specAt(MAINNET.zero8 - 1));
    // Mainnet activates Zero7 and Zero8 at the same timestamp: Zero7 never runs alone.
    try testing.expectEqual(ArcSpecId.ZERO8, try MAINNET.specAt(MAINNET.zero7));
    try testing.expectEqual(ArcSpecId.ZERO8, try MAINNET.specAt(MAINNET.zero9 - 1));
    try testing.expectEqual(ArcSpecId.ZERO9, try MAINNET.specAt(MAINNET.zero9));

    try testing.expectError(error.PreZero6Timestamp, TESTNET.specAt(1_779_894_516));
    try testing.expectEqual(ArcSpecId.ZERO6, try TESTNET.specAt(1_779_894_517));
    try testing.expectEqual(ArcSpecId.ZERO7, try TESTNET.specAt(1_781_791_200));
    try testing.expectEqual(ArcSpecId.ZERO8, try TESTNET.specAt(1_788_447_600));
    try testing.expectEqual(ArcSpecId.ZERO9, try TESTNET.specAt(1_796_655_600));

    for (ArcSpecId.ALL) |spec| {
        try testing.expectEqual(spec, try TESTNET.specAt(TESTNET.activation(spec)));
        try testing.expect((try MAINNET.specAt(MAINNET.activation(spec))).isAtLeast(spec));
    }
}

test "Arc fork predicates and chain identity" {
    try testing.expectEqual(@as(u64, 5_042), ArcChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 5_042_002), ArcChain.testnet.chainId());
    try testing.expectEqualStrings("arc", ArcChain.mainnet.name());
    try testing.expectEqual(Hardfork.OSAKA, ArcSpecId.ZERO6.toEthHardfork());
    try testing.expect(!ArcSpecId.ZERO7.debitMayEmptyAccount());
    try testing.expect(ArcSpecId.ZERO8.debitMayEmptyAccount());
    try testing.expect(!ArcSpecId.ZERO6.callFromActive());
    try testing.expect(ArcSpecId.ZERO7.callFromActive());
    try testing.expect(!ArcSpecId.ZERO8.ed25519Active());
    try testing.expect(ArcSpecId.ZERO9.checksCreateAddressBlocklist());
    try testing.expectEqual(ArcSpecId.ZERO8, ArcSpecId.DEFAULT);
}

test "Arc expected block gas limit falls back to the default outside chainspec bounds" {
    try testing.expectEqual(@as(u64, 30_000_000), expectedBlockGasLimit(null));
    try testing.expectEqual(@as(u64, 30_000_000), expectedBlockGasLimit(9_999_999));
    try testing.expectEqual(@as(u64, 10_000_000), expectedBlockGasLimit(10_000_000));
    try testing.expectEqual(@as(u64, 200_000_000), expectedBlockGasLimit(200_000_000));
    try testing.expectEqual(@as(u64, 30_000_000), expectedBlockGasLimit(200_000_001));
}
