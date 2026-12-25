//! Canonical registry of implemented EVM chains in Guillotine.
//!
//! Only implemented, consensus-tested chains are listed here (zero stubs).
//! L1 chains execute through `ChainHost` (`src/chains/host_common.zig`) or their
//! chain-specific host under `src/chains/<chain>/host.zig`. L2 rollups (`base`,
//! `op-mainnet`, `ink`, `worldchain`, `xlayer`, `arbitrum-one`, `arbitrum-nova`,
//! `robinhood`) execute through their dedicated L2 hosts in `src/layer2/` and
//! `src/chains/<chain>/host.zig` (`ChainHost` rejects L2 specs at comptime).
//! Adding a new chain requires one new directory `src/chains/<chain>/`, its
//! entry in `ChainId` / `specFor`, its host in `host_root.zig`, fuzz targets,
//! and benchmark coverage.

const std = @import("std");
const chain_spec = @import("chain_spec.zig");
const gnosis = @import("gnosis/mod.zig");
const cronos = @import("cronos/mod.zig");
const mantle = @import("mantle/mod.zig");
const polygon = @import("polygon/mod.zig");
const robinhood = @import("robinhood/mod.zig");
const hyperevm = @import("hyperevm/mod.zig");
const avalanche = @import("avalanche/mod.zig");
const flare = @import("flare/mod.zig");
const bsc = @import("bsc/mod.zig");
const monad = @import("monad/mod.zig");
const plasma = @import("plasma/mod.zig");
const arc = @import("arc/mod.zig");
const tempo = @import("tempo/mod.zig");
const ink = @import("ink/mod.zig");
const op_mainnet = @import("op_mainnet/mod.zig");
const worldchain = @import("worldchain/mod.zig");
const xlayer = @import("xlayer/mod.zig");

pub const ChainSpec = chain_spec.ChainSpec;

/// Implemented EVM chains addressable by canonical name.
pub const ChainId = enum {
    ethereum,
    base,
    op_mainnet,
    arbitrum_one,
    arbitrum_nova,
    polygon,
    polygon_amoy,
    hyperevm,
    hyperevm_testnet,
    avalanche_fuji,
    avalanche,
    flare,
    bsc,
    bsc_chapel,
    gnosis,
    gnosis_chiado,
    monad,
    monad_testnet,
    cronos,
    cronos_testnet,
    plasma,
    plasma_testnet,
    arc,
    arc_testnet,
    tempo,
    tempo_moderato,
    ink,
    ink_sepolia,
    mantle,
    mantle_sepolia,
    op_sepolia,
    worldchain,
    worldchain_sepolia,
    xlayer,
    xlayer_testnet,
    robinhood,
    robinhood_testnet,

    pub const ALL = [_]ChainId{
        .ethereum,
        .base,
        .op_mainnet,
        .arbitrum_one,
        .arbitrum_nova,
        .polygon,
        .polygon_amoy,
        .mantle,
        .mantle_sepolia,
        .hyperevm,
        .hyperevm_testnet,
        .avalanche_fuji,
        .avalanche,
        .flare,
        .bsc,
        .bsc_chapel,
        .gnosis,
        .gnosis_chiado,
        .monad,
        .monad_testnet,
        .cronos,
        .cronos_testnet,
        .plasma,
        .plasma_testnet,
        .arc,
        .arc_testnet,
        .tempo,
        .tempo_moderato,
        .ink,
        .ink_sepolia,
        .op_sepolia,
        .worldchain,
        .worldchain_sepolia,
        .xlayer,
        .xlayer_testnet,
        .robinhood,
        .robinhood_testnet,
    };

    pub fn numericId(self: ChainId) u64 {
        return switch (self) {
            .ethereum => 1,
            .base => 8_453,
            .op_mainnet => 10,
            .arbitrum_one => 42_161,
            .arbitrum_nova => 42_170,
            .gnosis => 100,
            .gnosis_chiado => 10_200,
            .mantle => 5000,
            .mantle_sepolia => 5003,
            .polygon => 137,
            .polygon_amoy => 80_002,
            .hyperevm => 999,
            .hyperevm_testnet => 998,
            .avalanche_fuji => 43_113,
            .avalanche => 43_114,
            .flare => 14,
            .bsc => 56,
            .bsc_chapel => 97,
            .monad => 143,
            .monad_testnet => 10_143,
            .cronos => 25,
            .cronos_testnet => 338,
            .plasma => 9_745,
            .plasma_testnet => 9_746,
            .arc => 5_042,
            .arc_testnet => 5_042_002,
            .tempo => 4_217,
            .tempo_moderato => 42_431,
            .ink => 57_073,
            .ink_sepolia => 763_373,
            .op_sepolia => 11_155_420,
            .worldchain => 480,
            .worldchain_sepolia => 4_801,
            .xlayer => 196,
            .xlayer_testnet => 1_952,
            .robinhood => 4_663,
            .robinhood_testnet => 46_630,
        };
    }

    pub fn fromNumericId(id: u64) ?ChainId {
        return switch (id) {
            1 => .ethereum,
            8_453 => .base,
            10 => .op_mainnet,
            42_161 => .arbitrum_one,
            42_170 => .arbitrum_nova,
            100 => .gnosis,
            10_200 => .gnosis_chiado,
            5000 => .mantle,
            5003 => .mantle_sepolia,
            137 => .polygon,
            80_002 => .polygon_amoy,
            999 => .hyperevm,
            998 => .hyperevm_testnet,
            43_113 => .avalanche_fuji,
            43_114 => .avalanche,
            14 => .flare,
            56 => .bsc,
            97 => .bsc_chapel,
            143 => .monad,
            10_143 => .monad_testnet,
            25 => .cronos,
            338 => .cronos_testnet,
            9_745 => .plasma,
            9_746 => .plasma_testnet,
            5_042 => .arc,
            5_042_002 => .arc_testnet,
            4_217 => .tempo,
            42_431 => .tempo_moderato,
            57_073 => .ink,
            763_373 => .ink_sepolia,
            11_155_420 => .op_sepolia,
            480 => .worldchain,
            4_801 => .worldchain_sepolia,
            196 => .xlayer,
            1_952 => .xlayer_testnet,
            4_663 => .robinhood,
            46_630 => .robinhood_testnet,
            else => null,
        };
    }

    pub fn name(self: ChainId) []const u8 {
        return switch (self) {
            .ethereum => "ethereum",
            .base => "base",
            .op_mainnet => "op-mainnet",
            .arbitrum_one => "arbitrum-one",
            .arbitrum_nova => "arbitrum-nova",
            .gnosis => "gnosis",
            .gnosis_chiado => "gnosis-chiado",
            .mantle => "mantle",
            .mantle_sepolia => "mantle-sepolia",
            .polygon => "polygon",
            .polygon_amoy => "polygon-amoy",
            .hyperevm => "hyperevm",
            .hyperevm_testnet => "hyperevm-testnet",
            .avalanche_fuji => "avalanche-fuji",
            .avalanche => "avalanche",
            .flare => "flare",
            .bsc => "bsc",
            .bsc_chapel => "bsc-chapel",
            .monad => "monad",
            .monad_testnet => "monad-testnet",
            .cronos => "cronos",
            .cronos_testnet => "cronos-testnet",
            .plasma => "plasma",
            .plasma_testnet => "plasma-testnet",
            .arc => "arc",
            .arc_testnet => "arc-testnet",
            .tempo => "tempo",
            .tempo_moderato => "tempo-moderato",
            .ink => "ink",
            .ink_sepolia => "ink-sepolia",
            .op_sepolia => "op-sepolia",
            .worldchain => "worldchain",
            .worldchain_sepolia => "worldchain-sepolia",
            .xlayer => "xlayer",
            .xlayer_testnet => "xlayer-testnet",
            .robinhood => "robinhood",
            .robinhood_testnet => "robinhood-testnet",
        };
    }
};

/// Ethereum Mainnet L1 canonical `ChainSpec` (Osaka / Fusaka tip).
pub const ETHEREUM_SPEC = ChainSpec{
    .name = "ethereum",
    .chain_id = 1,
    .native_symbol = "ETH",
    .family = .ethereum_l1,
    .hardfork = .OSAKA,
    .max_bytecode_size = 24_576,
    .max_initcode_size = 49_152,
    .block_gas_limit = 36_000_000,
    .tx_gas_limit_cap = 16_777_216,
    .block_time_ms = 12_000,
    .base_fee_sink = .burn,
    .gas_accounting = .gas_used,
    .enable_beacon_roots = true,
    .enable_historical_block_hashes = true,
    .enable_validator_deposits = true,
    .enable_validator_withdrawals = true,
    .recommended_dispatch_entries = 24_576,
    .recommended_dispatch_bytes = 1024 * 1024 * 1024,
    .recommended_jit_capacity = 24_576,
};

/// Base Mainnet `ChainSpec` (Denim / Azul / Osaka tip; L2 execution in `src/layer2/base/`).
pub const BASE_SPEC = ChainSpec{
    .name = "base",
    .chain_id = 8_453,
    .native_symbol = "ETH",
    .family = .op_stack,
    .hardfork = .OSAKA,
    .max_bytecode_size = 24_576,
    .max_initcode_size = 49_152,
    .block_gas_limit = 150_000_000,
    .tx_gas_limit_cap = 16_777_216,
    .block_time_ms = 200,
    .base_fee_sink = .{ .collector = chain_spec.Address.fromU256(0x4200000000000000000000000000000000000019) },
    .priority_fee_collector = chain_spec.Address.fromU256(0x4200000000000000000000000000000000000011),
    .gas_accounting = .op_stack_l1_da,
    .recommended_dispatch_entries = 16_384,
    .recommended_dispatch_bytes = 512 * 1024 * 1024,
    .recommended_jit_capacity = 8_192,
};

/// OP Mainnet `ChainSpec` at the Jovian tip (`src/chains/op_mainnet/`; L2 execution in
/// `src/layer2/optimism/`).
pub const OP_MAINNET_SPEC: ChainSpec = op_mainnet.MAINNET_SPEC;

/// Arbitrum One `ChainSpec` (ArbOS 40 Callisto / Prague; L2 execution in `src/layer2/arbitrum/`).
pub const ARBITRUM_ONE_SPEC = ChainSpec{
    .name = "arbitrum-one",
    .chain_id = 42_161,
    .native_symbol = "ETH",
    .family = .arbitrum_orbit,
    .hardfork = .PRAGUE,
    .max_bytecode_size = 24_576,
    .max_initcode_size = 49_152,
    .block_gas_limit = 32_000_000,
    .block_time_ms = 250,
    .base_fee_sink = .burn,
    .gas_accounting = .arbitrum_2d,
    .recommended_dispatch_entries = 16_384,
    .recommended_dispatch_bytes = 512 * 1024 * 1024,
    .recommended_jit_capacity = 8_192,
};

/// Arbitrum Nova `ChainSpec` (ArbOS 40 AnyTrust / Prague; L2 execution in `src/layer2/arbitrum/`).
pub const ARBITRUM_NOVA_SPEC = ChainSpec{
    .name = "arbitrum-nova",
    .chain_id = 42_170,
    .native_symbol = "ETH",
    .family = .arbitrum_orbit,
    .hardfork = .PRAGUE,
    .max_bytecode_size = 24_576,
    .max_initcode_size = 49_152,
    .block_gas_limit = 32_000_000,
    .block_time_ms = 250,
    .base_fee_sink = .burn,
    .gas_accounting = .arbitrum_2d,
    .recommended_dispatch_entries = 8_192,
    .recommended_dispatch_bytes = 256 * 1024 * 1024,
    .recommended_jit_capacity = 4_096,
};

/// Return the canonical `ChainSpec` for an implemented `ChainId`.
pub fn specFor(comptime chain: ChainId) ChainSpec {
    return switch (chain) {
        .ethereum => ETHEREUM_SPEC,
        .base => BASE_SPEC,
        .op_mainnet => op_mainnet.MAINNET_SPEC,
        .arbitrum_one => ARBITRUM_ONE_SPEC,
        .arbitrum_nova => ARBITRUM_NOVA_SPEC,
        .gnosis => gnosis.MAINNET_SPEC,
        .gnosis_chiado => gnosis.CHIADO_SPEC,
        .mantle => mantle.MAINNET_SPEC,
        .mantle_sepolia => mantle.SEPOLIA_SPEC,
        .polygon => polygon.MAINNET_SPEC,
        .polygon_amoy => polygon.AMOY_SPEC,
        .hyperevm => hyperevm.MAINNET_SPEC,
        .hyperevm_testnet => hyperevm.TESTNET_SPEC,
        .avalanche_fuji => avalanche.FUJI_SPEC,
        .avalanche => avalanche.MAINNET_SPEC,
        .flare => flare.MAINNET_SPEC,
        .bsc => bsc.MAINNET_SPEC,
        .bsc_chapel => bsc.CHAPEL_SPEC,
        .monad => monad.MAINNET_SPEC,
        .monad_testnet => monad.TESTNET_SPEC,
        .cronos => cronos.MAINNET_SPEC,
        .cronos_testnet => cronos.TESTNET_SPEC,
        .plasma => plasma.MAINNET_SPEC,
        .plasma_testnet => plasma.TESTNET_SPEC,
        .arc => arc.MAINNET_SPEC,
        .arc_testnet => arc.TESTNET_SPEC,
        .tempo => tempo.MAINNET_SPEC,
        .tempo_moderato => tempo.MODERATO_SPEC,
        .ink => ink.MAINNET_SPEC,
        .ink_sepolia => ink.SEPOLIA_SPEC,
        .op_sepolia => op_mainnet.SEPOLIA_SPEC,
        .worldchain => worldchain.MAINNET_SPEC,
        .worldchain_sepolia => worldchain.SEPOLIA_SPEC,
        .xlayer => xlayer.MAINNET_SPEC,
        .xlayer_testnet => xlayer.TESTNET_SPEC,
        .robinhood => robinhood.MAINNET_SPEC,
        .robinhood_testnet => robinhood.TESTNET_SPEC,
    };
}

const testing = std.testing;

test "ChainId registry roundtrip and ChainSpec validation" {
    try testing.expectEqual(@typeInfo(ChainId).@"enum".field_names.len, ChainId.ALL.len);
    inline for (ChainId.ALL) |cid| {
        const spec = comptime specFor(cid);
        comptime spec.validate();
        try testing.expectEqual(cid.numericId(), spec.chain_id);
        try testing.expectEqualStrings(cid.name(), spec.name);
        try testing.expectEqual(cid, ChainId.fromNumericId(cid.numericId()).?);
    }
    try testing.expect(ChainId.fromNumericId(0) == null);
}

test "Opcode 0x44 returns the header difficulty only on chains without beacon randomness" {
    inline for (ChainId.ALL) |cid| {
        const expected = switch (cid) {
            .bsc, .bsc_chapel, .polygon, .polygon_amoy, .avalanche, .avalanche_fuji, .flare => true,
            else => false,
        };
        try testing.expectEqual(expected, (comptime specFor(cid)).prevrandao_is_difficulty);
    }
}
