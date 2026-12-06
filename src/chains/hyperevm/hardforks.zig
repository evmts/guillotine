//! HyperEVM (Hyperliquid) networks, HL spec identifiers, and block-height activations.
//!
//! Sources:
//! - Hyperliquid docs, "HyperEVM": mainnet chain ID `999`, testnet `998`, "The HyperEVM
//!   uses the Cancun hardfork without blobs."
//! - `hl-archive-node/nanoreth` (`node-builder`): `src/chainspec/hl.rs` (`HL_HARDFORKS`
//!   Frontier..Cancun at genesis, no Prague), `src/evm/spec.rs` (`HlSpecId { V1, V2 }`, both
//!   `SpecId::CANCUN`), `src/node/evm/mrb.rs` (MRB activation heights),
//!   `src/node/evm/executor.rs` (`COREWRITER_ENABLED_BLOCK_NUMBER`,
//!   `WARM_PRECOMPILES_BLOCK_NUMBER`).
//! - Live header bisection of `eth_getBlockByNumber` on `rpc.hyperliquid.xyz/evm` and
//!   `rpc.hyperliquid-testnet.xyz/evm` for the small-block 2M -> 3M gas limit step.

const std = @import("std");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;

/// Canonical HyperEVM networks.
pub const HyperEvmChain = enum {
    mainnet,
    testnet,

    pub fn chainId(self: HyperEvmChain) u64 {
        return switch (self) {
            .mainnet => 999,
            .testnet => 998,
        };
    }

    pub fn name(self: HyperEvmChain) []const u8 {
        return switch (self) {
            .mainnet => "hyperevm",
            .testnet => "hyperevm-testnet",
        };
    }

    pub fn schedule(self: HyperEvmChain) Schedule {
        return switch (self) {
            .mainnet => MAINNET,
            .testnet => TESTNET,
        };
    }

    pub fn fromChainId(chain_id: u64) ?HyperEvmChain {
        return switch (chain_id) {
            999 => .mainnet,
            998 => .testnet,
            else => null,
        };
    }
};

/// HyperEVM execution spec identifiers in activation order (nanoreth `HlSpecId`).
pub const HlSpecId = enum(u8) {
    /// Cancun without blobs, unmodified Cancun precompile prices.
    V1 = 0,
    /// MRB precompile resource accounting and Osaka ModExp (EIP-7823 bounds, EIP-7883 price).
    V2 = 1,

    pub const ALL = [_]HlSpecId{ .V1, .V2 };
    pub const DEFAULT: HlSpecId = .V2;

    pub fn isAtLeast(self: HlSpecId, other: HlSpecId) bool {
        return @backingInt(self) >= @backingInt(other);
    }

    /// Both HL specs execute Cancun opcodes and gas rules.
    pub fn toEthHardfork(self: HlSpecId) Hardfork {
        return switch (self) {
            .V1, .V2 => .CANCUN,
        };
    }

    pub fn slug(self: HlSpecId) []const u8 {
        return switch (self) {
            .V1 => "v1",
            .V2 => "v2-mrb",
        };
    }
};

/// Block-height activations of one HyperEVM network.
pub const Schedule = struct {
    /// First block that runs with the CoreWriter system contract deployed at `0x3333...3333`.
    core_writer: u64,
    /// First block where every read precompile `0x800..=highest` is a warm precompile.
    warm_read_precompiles: u64,
    /// First small block with the 3,000,000 gas limit (2,000,000 before).
    small_block_3m: u64,
    /// First block executed under `HlSpecId.V2` (MRB).
    mrb: u64,

    pub fn specAt(self: Schedule, block_number: u64) HlSpecId {
        return if (block_number >= self.mrb) .V2 else .V1;
    }

    pub fn activationBlock(self: Schedule, spec: HlSpecId) u64 {
        return switch (spec) {
            .V1 => 0,
            .V2 => self.mrb,
        };
    }

    pub fn coreWriterDeployed(self: Schedule, block_number: u64) bool {
        return block_number >= self.core_writer;
    }

    pub fn readPrecompilesWarm(self: Schedule, block_number: u64) bool {
        return block_number >= self.warm_read_precompiles;
    }
};

/// nanoreth applies the same CoreWriter and warm-precompile heights on both networks.
pub const CORE_WRITER_ENABLED_BLOCK: u64 = 7_578_300;
pub const WARM_READ_PRECOMPILES_BLOCK: u64 = 8_197_684;

pub const MAINNET = Schedule{
    .core_writer = CORE_WRITER_ENABLED_BLOCK,
    .warm_read_precompiles = WARM_READ_PRECOMPILES_BLOCK,
    .small_block_3m = 18_024_706,
    .mrb = 50_988_232,
};

pub const TESTNET = Schedule{
    .core_writer = CORE_WRITER_ENABLED_BLOCK,
    .warm_read_precompiles = WARM_READ_PRECOMPILES_BLOCK,
    .small_block_3m = 36_182_865,
    .mrb = 69_259_950,
};

const testing = std.testing;

test "HyperEvm chain IDs, names, and fromChainId roundtrip" {
    try testing.expectEqual(@as(u64, 999), HyperEvmChain.mainnet.chainId());
    try testing.expectEqual(@as(u64, 998), HyperEvmChain.testnet.chainId());
    try testing.expectEqual(HyperEvmChain.mainnet, HyperEvmChain.fromChainId(999).?);
    try testing.expectEqual(HyperEvmChain.testnet, HyperEvmChain.fromChainId(998).?);
    try testing.expect(HyperEvmChain.fromChainId(1) == null);
    try testing.expectEqualStrings("hyperevm", HyperEvmChain.mainnet.name());
}

test "HyperEvm HlSpecId is Cancun on both specs and switches at the MRB height" {
    try testing.expectEqual(@typeInfo(HlSpecId).@"enum".field_names.len, HlSpecId.ALL.len);
    for (HlSpecId.ALL) |spec| try testing.expectEqual(Hardfork.CANCUN, spec.toEthHardfork());
    try testing.expect(HlSpecId.V2.isAtLeast(.V1));
    try testing.expect(!HlSpecId.V1.isAtLeast(.V2));

    try testing.expectEqual(HlSpecId.V1, MAINNET.specAt(50_988_231));
    try testing.expectEqual(HlSpecId.V2, MAINNET.specAt(50_988_232));
    try testing.expectEqual(HlSpecId.V1, TESTNET.specAt(69_259_949));
    try testing.expectEqual(HlSpecId.V2, TESTNET.specAt(69_259_950));
    try testing.expectEqual(@as(u64, 0), MAINNET.activationBlock(.V1));
    try testing.expectEqual(@as(u64, 50_988_232), MAINNET.activationBlock(.V2));
}

test "HyperEvm CoreWriter and warm read precompile heights are inclusive" {
    try testing.expect(!MAINNET.coreWriterDeployed(7_578_299));
    try testing.expect(MAINNET.coreWriterDeployed(7_578_300));
    try testing.expect(!MAINNET.readPrecompilesWarm(8_197_683));
    try testing.expect(MAINNET.readPrecompilesWarm(8_197_684));
}
