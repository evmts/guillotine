//! Monad revision identifiers and Mainnet/Testnet activation schedules.
//!
//! Source: `category-labs/monad` `category/vm/evm/monad/revision.h`,
//! `category/vm/evm/traits.hpp` (`MonadTraits`), and
//! `category/execution/monad/chain/monad_{mainnet,testnet}.cpp`. Block gas
//! limits follow `category-labs/monad-bft` `monad-chain-config/src/revision.rs`.

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Canonical Monad networks.
pub const MonadChain = enum {
    mainnet,
    testnet,

    pub fn chainId(self: MonadChain) u64 {
        return switch (self) {
            .mainnet => 143,
            .testnet => 10_143,
        };
    }

    pub fn name(self: MonadChain) []const u8 {
        return switch (self) {
            .mainnet => "monad",
            .testnet => "monad-testnet",
        };
    }

    pub fn schedule(self: MonadChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }

    pub fn fromChainId(chain_id: u64) ?MonadChain {
        return switch (chain_id) {
            143 => .mainnet,
            10_143 => .testnet,
            else => null,
        };
    }
};

/// Monad execution revisions in activation order (`enum monad_revision`).
pub const MonadRevision = enum(u8) {
    MONAD_ZERO = 0,
    MONAD_ONE = 1,
    MONAD_TWO = 2,
    MONAD_THREE = 3,
    MONAD_FOUR = 4,
    MONAD_FIVE = 5,
    MONAD_SIX = 6,
    MONAD_SEVEN = 7,
    MONAD_EIGHT = 8,
    MONAD_NINE = 9,
    MONAD_TEN = 10,

    /// Latest revision with a finalized upstream specification (`MONAD_LATEST_STABLE_REVISION`).
    pub const LATEST_STABLE = MonadRevision.MONAD_TEN;

    pub const ALL = [_]MonadRevision{
        .MONAD_ZERO, .MONAD_ONE,   .MONAD_TWO,   .MONAD_THREE, .MONAD_FOUR, .MONAD_FIVE,
        .MONAD_SIX,  .MONAD_SEVEN, .MONAD_EIGHT, .MONAD_NINE,  .MONAD_TEN,
    };

    pub fn isAtLeast(self: MonadRevision, target: MonadRevision) bool {
        return @backingInt(self) >= @backingInt(target);
    }

    pub fn isBefore(self: MonadRevision, target: MonadRevision) bool {
        return @backingInt(self) < @backingInt(target);
    }

    pub fn slug(self: MonadRevision) []const u8 {
        return switch (self) {
            .MONAD_ZERO => "monad-zero",
            .MONAD_ONE => "monad-one",
            .MONAD_TWO => "monad-two",
            .MONAD_THREE => "monad-three",
            .MONAD_FOUR => "monad-four",
            .MONAD_FIVE => "monad-five",
            .MONAD_SIX => "monad-six",
            .MONAD_SEVEN => "monad-seven",
            .MONAD_EIGHT => "monad-eight",
            .MONAD_NINE => "monad-nine",
            .MONAD_TEN => "monad-ten",
        };
    }

    /// Underlying Ethereum execution hardfork (`MonadTraits::evm_rev`).
    pub fn toEthHardfork(self: MonadRevision) Hardfork {
        if (self.isAtLeast(.MONAD_NINE)) return .OSAKA;
        if (self.isAtLeast(.MONAD_FOUR)) return .PRAGUE;
        return .CANCUN;
    }

    /// `MonadTraits::max_code_size`: 128 KiB from MONAD_TWO, EIP-170 before.
    pub fn maxCodeSize(self: MonadRevision) u32 {
        return if (self.isAtLeast(.MONAD_TWO)) 131_072 else 24_576;
    }

    /// `MonadTraits::max_initcode_size`: 256 KiB from MONAD_FOUR, EIP-3860 before.
    pub fn maxInitCodeSize(self: MonadRevision) u32 {
        return if (self.isAtLeast(.MONAD_FOUR)) 262_144 else 49_152;
    }

    /// `MonadTraits::charges_gas_limit`: the sender pays `gas_limit * price` with no refund.
    pub fn chargesGasLimit(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_ONE);
    }

    /// `MonadTraits::monad_pricing_version`: 1 from MONAD_SEVEN (Monad spec section 4).
    pub fn pricingVersion(self: MonadRevision) u8 {
        return if (self.isAtLeast(.MONAD_SEVEN)) 1 else 0;
    }

    /// `MonadTraits::staking_active`: staking precompile `0x1000` and system transactions.
    pub fn stakingActive(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_FOUR);
    }

    /// `MonadTraits::reserve_balance_active`.
    pub fn reserveBalanceActive(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_FOUR);
    }

    /// `MonadTraits::eip_7951_active`: `P256VERIFY` at `0x0100` (6900 gas).
    pub fn p256VerifyActive(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_FOUR);
    }

    /// `MonadTraits::bumps_nonce_on_unfunded_create`.
    pub fn bumpsNonceOnUnfundedCreate(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_FIVE);
    }

    /// `staking::tracks_proposer_val_id`: `getProposerValId()` exists from MONAD_FIVE.
    pub fn tracksProposerValId(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_FIVE);
    }

    /// MIP-3 linear memory cost and 8 MiB call-stack memory bound.
    pub fn mip3Active(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_NINE);
    }

    /// MIP-4 reserve-balance precompile at `0x1001`.
    pub fn mip4Active(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_NINE);
    }

    /// MIP-8 page-encoded storage and page-based `SSTORE` pricing.
    pub fn mip8Active(self: MonadRevision) bool {
        return self.isAtLeast(.MONAD_TEN);
    }

    /// Consensus proposal gas limit while this revision was the mainnet tip
    /// (`monad-bft` `ChainParams.proposal_gas_limit`). The limit is activated by
    /// consensus round, not by execution revision: 150M (`V_0_8_0`/`V_0_10_0`),
    /// 200M (`V_0_11_0`, 2025-11-04), 150M again (`V_0_12_0`, 2026-07-23).
    pub fn blockGasLimit(self: MonadRevision) u64 {
        if (self.isAtLeast(.MONAD_TEN)) return 150_000_000;
        if (self.isAtLeast(.MONAD_SIX)) return 200_000_000;
        return 150_000_000;
    }

    /// Consensus vote pace while this revision was the mainnet tip (`ChainParams.vote_pace`).
    pub fn blockTimeMs(self: MonadRevision) u64 {
        if (self.isAtLeast(.MONAD_TEN)) return 300;
        if (self.isAtLeast(.MONAD_THREE)) return 400;
        return 500;
    }
};

/// Per-transaction gas cap enforced by consensus static validation (`TFM_MAX_GAS_LIMIT`).
pub const TX_GAS_LIMIT_CAP: u64 = 30_000_000;

/// Timestamp activation schedule of one Monad network. `null` means never activated.
pub const Schedule = struct {
    activations: [MonadRevision.ALL.len]?u64,

    /// Revision active at `timestamp` (`MonadChain::get_monad_revision`).
    pub fn revisionAt(self: Schedule, timestamp: u64) MonadRevision {
        var current = MonadRevision.MONAD_ZERO;
        for (MonadRevision.ALL, self.activations) |rev, maybe_ts| {
            const ts = maybe_ts orelse continue;
            if (timestamp >= ts) current = rev;
        }
        return current;
    }

    pub fn activationOf(self: Schedule, rev: MonadRevision) ?u64 {
        return self.activations[@backingInt(rev)];
    }
};

/// Monad Mainnet (`143`): genesis runs MONAD_TWO; MONAD_FOUR and MONAD_FIVE never
/// had their own window (the chain jumped MONAD_THREE -> MONAD_SIX).
pub const MAINNET = Schedule{
    .activations = .{
        null, // MONAD_ZERO
        null, // MONAD_ONE
        0, // MONAD_TWO (genesis)
        1_755_091_800, // MONAD_THREE 2025-08-13T13:30:00Z
        null, // MONAD_FOUR
        null, // MONAD_FIVE
        1_762_266_600, // MONAD_SIX 2025-11-04T14:30:00Z
        1_762_525_800, // MONAD_SEVEN 2025-11-07T14:30:00Z
        1_763_649_000, // MONAD_EIGHT 2025-11-20T14:30:00Z
        1_773_930_600, // MONAD_NINE 2026-03-19T14:30:00Z
        1_788_359_400, // MONAD_TEN 2026-09-02T14:30:00Z
    },
};

/// Monad Testnet (`10143`).
pub const TESTNET = Schedule{
    .activations = .{
        0, // MONAD_ZERO (genesis)
        1_739_559_600, // MONAD_ONE 2025-02-14T19:00:00Z
        1_741_978_800, // MONAD_TWO 2025-03-14T19:00:00Z
        1_755_005_400, // MONAD_THREE 2025-08-12T13:30:00Z
        1_760_448_600, // MONAD_FOUR 2025-10-14T13:30:00Z
        1_761_658_200, // MONAD_FIVE 2025-10-28T13:30:00Z
        1_761_917_400, // MONAD_SIX 2025-10-31T13:30:00Z
        1_762_353_000, // MONAD_SEVEN 2025-11-05T14:30:00Z
        1_763_562_600, // MONAD_EIGHT 2025-11-19T14:30:00Z
        1_773_153_000, // MONAD_NINE 2026-03-10T14:30:00Z
        1_786_545_000, // MONAD_TEN 2026-08-12T14:30:00Z
    },
};

const testing = std.testing;

test "Monad mainnet and testnet schedules resolve every published activation" {
    try testing.expectEqual(MonadRevision.MONAD_TWO, MAINNET.revisionAt(0));
    try testing.expectEqual(MonadRevision.MONAD_THREE, MAINNET.revisionAt(1_755_091_800));
    try testing.expectEqual(MonadRevision.MONAD_THREE, MAINNET.revisionAt(1_762_266_599));
    try testing.expectEqual(MonadRevision.MONAD_SIX, MAINNET.revisionAt(1_762_266_600));
    try testing.expectEqual(MonadRevision.MONAD_SEVEN, MAINNET.revisionAt(1_762_525_800));
    try testing.expectEqual(MonadRevision.MONAD_EIGHT, MAINNET.revisionAt(1_763_649_000));
    try testing.expectEqual(MonadRevision.MONAD_NINE, MAINNET.revisionAt(1_773_930_600));
    try testing.expectEqual(MonadRevision.MONAD_TEN, MAINNET.revisionAt(1_788_359_400));
    try testing.expectEqual(MonadRevision.MONAD_TEN, MAINNET.revisionAt(std.math.maxInt(u64)));

    try testing.expectEqual(MonadRevision.MONAD_ZERO, TESTNET.revisionAt(0));
    try testing.expectEqual(MonadRevision.MONAD_FOUR, TESTNET.revisionAt(1_760_448_600));
    try testing.expectEqual(MonadRevision.MONAD_FIVE, TESTNET.revisionAt(1_761_658_200));
    try testing.expectEqual(MonadRevision.MONAD_TEN, TESTNET.revisionAt(1_786_545_000));
    try testing.expect(MAINNET.activationOf(.MONAD_FOUR) == null);
    try testing.expectEqual(@as(?u64, 1_762_525_800), MAINNET.activationOf(.MONAD_SEVEN));
}

test "MonadRevision parameters match MonadTraits" {
    try testing.expectEqual(@typeInfo(MonadRevision).@"enum".field_names.len, MonadRevision.ALL.len);
    for (MonadRevision.ALL, 0..) |rev, i| try testing.expectEqual(@as(u8, @intCast(i)), @backingInt(rev));

    try testing.expectEqual(@as(u32, 24_576), MonadRevision.MONAD_ONE.maxCodeSize());
    try testing.expectEqual(@as(u32, 131_072), MonadRevision.MONAD_TWO.maxCodeSize());
    try testing.expectEqual(@as(u32, 49_152), MonadRevision.MONAD_THREE.maxInitCodeSize());
    try testing.expectEqual(@as(u32, 262_144), MonadRevision.MONAD_FOUR.maxInitCodeSize());
    try testing.expectEqual(Hardfork.CANCUN, MonadRevision.MONAD_THREE.toEthHardfork());
    try testing.expectEqual(Hardfork.PRAGUE, MonadRevision.MONAD_EIGHT.toEthHardfork());
    try testing.expectEqual(Hardfork.OSAKA, MonadRevision.MONAD_NINE.toEthHardfork());
    try testing.expect(!MonadRevision.MONAD_ZERO.chargesGasLimit());
    try testing.expect(MonadRevision.MONAD_ONE.chargesGasLimit());
    try testing.expectEqual(@as(u8, 0), MonadRevision.MONAD_SIX.pricingVersion());
    try testing.expectEqual(@as(u8, 1), MonadRevision.MONAD_SEVEN.pricingVersion());
    try testing.expect(!MonadRevision.MONAD_EIGHT.mip3Active());
    try testing.expect(MonadRevision.MONAD_NINE.mip3Active() and MonadRevision.MONAD_NINE.mip4Active());
    try testing.expect(!MonadRevision.MONAD_NINE.mip8Active());
    try testing.expect(MonadRevision.MONAD_TEN.mip8Active());
    try testing.expectEqual(@as(u64, 200_000_000), MonadRevision.MONAD_EIGHT.blockGasLimit());
    try testing.expectEqual(@as(u64, 150_000_000), MonadRevision.MONAD_TEN.blockGasLimit());
    try testing.expectEqual(@as(u64, 30_000_000), TX_GAS_LIMIT_CAP);
}
